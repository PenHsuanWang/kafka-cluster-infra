#!/usr/bin/env bash
# ==============================================================================
# KIQ-PR01 Safe Lifecycle Management (stop / down / purge)
#
# Operations:
#   stop   (default) - Stop project containers; preserve containers & data volumes
#   down             - Remove project containers & network; preserve data volumes
#   purge            - Explicit destructive removal of verified project-owned volumes
#                      ONLY. Requires --confirm-project <exact COMPOSE_PROJECT_NAME>
#                      (or CONFIRM_PROJECT=<exact COMPOSE_PROJECT_NAME>).
#
# Safety guarantees (R03):
#   - Non-interactive (automation-friendly; never prompts on stdin)
#   - stop and down NEVER pass -v / --volumes
#   - purge fails closed on Compose config failure, volume enumeration/inspect
#     failure, external/shared/ambiguous volumes, cross-dir project mismatch
#     (no bypass allowed), or unrelated container references BEFORE any mutation
#   - Partial volume removal failures are reported explicitly with remaining targets
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/runtime.sh
. "${SCRIPT_DIR}/lib/runtime.sh"

ACTION="stop"
CONFIRM_ARG="${CONFIRM_PROJECT:-}"

if [ "$#" -gt 0 ]; then
    case "$1" in
        stop|down|purge)
            ACTION="$1"
            shift
            ;;
        -h|--help)
            cat <<'EOF'
Usage: scripts/stop-cluster.sh [stop|down|purge] [--confirm-project <project>]

Actions:
  stop   Stop project containers gracefully; preserve containers and data volumes (default)
  down   Remove project containers and network; preserve all persistent data volumes
  purge  Destructively remove ONLY verified project-owned persistent data volumes.
         Requires --confirm-project <exact-COMPOSE_PROJECT_NAME> or CONFIRM_PROJECT env var.
EOF
            exit 0
            ;;
    esac
fi

while [ "$#" -gt 0 ]; do
    case "$1" in
        --confirm-project)
            [ "$#" -ge 2 ] || { kiq_log_err "--confirm-project requires a project name"; exit 2; }
            CONFIRM_ARG="$2"
            shift 2
            ;;
        -h|--help)
            cat <<'EOF'
Usage: scripts/stop-cluster.sh [stop|down|purge] [--confirm-project <project>]
EOF
            exit 0
            ;;
        *)
            kiq_log_err "Unknown argument: $1"
            exit 2
            ;;
    esac
done

kiq_load_runtime_config
kiq_validate_config
kiq_detect_compose_cmd

case "$ACTION" in
    stop)
        kiq_verify_project_identity standard
        kiq_log_info "=== Stopping Kafka Cluster (project: ${COMPOSE_PROJECT_NAME}) ==="
        if ! running_ids="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" ps \
            --filter "label=com.docker.compose.project=${COMPOSE_PROJECT_NAME}" \
            --format '{{.ID}}' 2>&1)"; then
            kiq_log_err "Failed to query running containers for project '${COMPOSE_PROJECT_NAME}': ${running_ids}"
            exit 1
        fi
        if [ -z "$running_ids" ]; then
            kiq_log_ok "No running containers for project '${COMPOSE_PROJECT_NAME}' (data volumes preserved)"
            exit 0
        fi
        kiq_compose_timeout "$COMPOSE_UP_TIMEOUT_SECONDS" stop
        kiq_log_ok "All services stopped for project '${COMPOSE_PROJECT_NAME}' (containers and data volumes preserved)"
        ;;

    down)
        kiq_verify_project_identity standard
        kiq_log_info "=== Removing Containers & Network (project: ${COMPOSE_PROJECT_NAME}, volumes PRESERVED) ==="
        kiq_compose_timeout "$COMPOSE_UP_TIMEOUT_SECONDS" down --remove-orphans
        kiq_log_ok "Project containers and network removed; persistent data volumes preserved"
        ;;

    purge)
        kiq_log_info "=== Guarded Purge Requested (project: ${COMPOSE_PROJECT_NAME}) ==="
        if [ -z "$CONFIRM_ARG" ]; then
            kiq_log_err "Purge rejected: explicit project confirmation is required."
            kiq_log_err "Re-run with: make purge CONFIRM_PROJECT=${COMPOSE_PROJECT_NAME}"
            kiq_log_err "Or:          ./scripts/stop-cluster.sh purge --confirm-project ${COMPOSE_PROJECT_NAME}"
            exit 1
        fi
        if [ "$CONFIRM_ARG" != "$COMPOSE_PROJECT_NAME" ]; then
            kiq_log_err "Purge rejected: confirmation '${CONFIRM_ARG}' does not match resolved project '${COMPOSE_PROJECT_NAME}'."
            exit 1
        fi

        # 1. Strict project identity verification (disallows ALLOW_CROSS_DIR_PROJECT bypass)
        kiq_verify_project_identity strict

        # 2. Fail-closed effective Compose config & external-volume check (MUST succeed before mutation)
        cfg_json=""
        if ! cfg_json="$(kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" config --format json 2>&1)"; then
            kiq_log_err "Purge aborted (fail-closed): unable to render effective Compose configuration: $(printf "%s" "$cfg_json" | head -n 1)"
            exit 1
        fi

        if ! ext_check_err="$(python3 -c '
import json, sys
try:
    data = json.loads(sys.argv[1])
except Exception as exc:
    print(f"invalid JSON from compose config: {exc}")
    sys.exit(1)
if not isinstance(data, dict):
    print("compose config root is not a JSON object")
    sys.exit(1)
expected_keys = set(sys.argv[2].split())
vols = data.get("volumes")
if not isinstance(vols, dict) or not vols:
    print("compose config contains no verifiable volumes section")
    sys.exit(1)
for name, spec in vols.items():
    if name not in expected_keys:
        print(f"unexpected volume key in compose config: {name}")
        sys.exit(1)
    if isinstance(spec, dict) and spec.get("external"):
        print(f"external/shared volume detected in compose config: {name}")
        sys.exit(1)
    if isinstance(spec, dict) and spec.get("name"):
        # Explicit custom global volume name may point to shared external volume
        actual_name = spec["name"]
        expected_full = f"{sys.argv[3]}_{name}"
        if actual_name != expected_full:
            print(f"non-canonical volume name for {name}: {actual_name} (expected {expected_full})")
            sys.exit(1)
' "$cfg_json" "$KIQ_EXPECTED_VOLUME_KEYS" "$COMPOSE_PROJECT_NAME" 2>&1)"; then
            kiq_log_err "Purge aborted (fail-closed): ${ext_check_err}"
            exit 1
        fi

        # 3. Fail-closed strict enumeration & ownership verification of all target volumes
        owned_vols=""
        if ! owned_vols="$(kiq_list_owned_volumes strict)"; then
            kiq_log_err "Purge aborted (fail-closed): target volume ownership verification failed"
            exit 1
        fi

        # 4. Pre-flight check ALL target volumes before mutating ANY container or volume
        if [ -n "$owned_vols" ]; then
            while IFS= read -r v; do
                [ -z "$v" ] && continue
                if ! kiq_is_owned_volume "$v"; then
                    kiq_log_err "Purge aborted (fail-closed): volume '${v}' failed ownership verification"
                    exit 1
                fi
                if ! kiq_verify_volume_not_referenced_by_others "$v"; then
                    kiq_log_err "Purge aborted (fail-closed): volume '${v}' is referenced by unrelated container(s)"
                    exit 1
                fi
            done <<< "$owned_vols"
        fi

        printf "Target project: %s\n" "$COMPOSE_PROJECT_NAME"
        printf "Repo root:      %s\n" "$KIQ_REPO_ROOT"
        if [ -z "$owned_vols" ]; then
            printf "Owned volumes:  (none found)\n"
        else
            printf "Verified owned volumes to remove:\n"
            while IFS= read -r v; do
                [ -z "$v" ] && continue
                printf "  - %s\n" "$v"
            done <<< "$owned_vols"
        fi

        # 5. Remove project containers and network WITHOUT -v (bounded)
        if ! kiq_compose_timeout "$COMPOSE_UP_TIMEOUT_SECONDS" down --remove-orphans; then
            kiq_log_err "Purge aborted: failed to bring down project containers/network before volume deletion"
            exit 1
        fi

        # 6. Remove ONLY explicitly verified owned volumes one by one; report partial failures explicitly
        removed_vols=""
        failed_vols=""
        removed_count=0
        failed_count=0

        if [ -n "$owned_vols" ]; then
            while IFS= read -r v; do
                [ -z "$v" ] && continue
                if ! kiq_is_owned_volume "$v"; then
                    kiq_log_err "Refusing to remove volume '${v}': ownership check failed during execution"
                    failed_vols="${failed_vols} ${v}"
                    failed_count=$((failed_count + 1))
                    continue
                fi
                if rm_err="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" volume rm "$v" 2>&1)"; then
                    removed_vols="${removed_vols} ${v}"
                    removed_count=$((removed_count + 1))
                else
                    kiq_log_err "Failed to remove owned volume '${v}': ${rm_err}"
                    failed_vols="${failed_vols} ${v}"
                    failed_count=$((failed_count + 1))
                fi
            done <<< "$owned_vols"
        fi

        if [ "$failed_count" -gt 0 ]; then
            kiq_log_err "PARTIAL PURGE FAILURE for project '${COMPOSE_PROJECT_NAME}': removed=${removed_count} (${removed_vols:- none}), failed=${failed_count} (${failed_vols})"
            exit 1
        fi

        kiq_log_ok "Purge complete for project '${COMPOSE_PROJECT_NAME}' (${removed_count} owned volume(s) removed; unrelated resources untouched)"
        ;;
esac
