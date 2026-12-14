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
# shellcheck source=scripts/lib/kraft-storage.sh
. "${SCRIPT_DIR}/lib/kraft-storage.sh"

ACTION="stop"
CONFIRM_ARG="${CONFIRM_PROJECT:-}"
CONFIRM_VOLUME_ONLY="${CONFIRM_VOLUME_ONLY:-false}"
RUN_MANIFEST_ARG="${KIQ_RUN_MANIFEST_FILE:-}"
RUN_ID_ARG="${KIQ_RUN_ID:-}"

if [ "$#" -gt 0 ]; then
    case "$1" in
        stop|restart|down|purge)
            ACTION="$1"
            shift
            ;;
        -h|--help)
            cat <<'EOF'
Usage: scripts/stop-cluster.sh [stop|restart|down|purge] [--confirm-project <project>]

Actions:
  stop     Stop project containers gracefully; preserve containers and data volumes (default)
  restart  Safely restart project containers (in KRaft mode, verifies all 6 volumes & Cluster ID
           before restarting brokers/controllers with KIQ_KRAFT_ALLOW_INITIAL_FORMAT=false)
  down     Remove project containers and network; preserve all persistent data volumes
  purge    Destructively remove ONLY verified project-owned persistent data volumes.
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
        --confirm-volume-only)
            CONFIRM_VOLUME_ONLY="true"
            shift
            ;;
        --run-manifest)
            [ "$#" -ge 2 ] || { kiq_log_err "--run-manifest requires a file path"; exit 2; }
            RUN_MANIFEST_ARG="$2"
            shift 2
            ;;
        --run-id)
            [ "$#" -ge 2 ] || { kiq_log_err "--run-id requires a run ID"; exit 2; }
            RUN_ID_ARG="$2"
            shift 2
            ;;
        -h|--help)
            cat <<'EOF'
Usage: scripts/stop-cluster.sh [stop|down|purge] [--confirm-project <project>] [--confirm-volume-only]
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
        kiq_log_info "=== Stopping Kafka Cluster (runtime: ${KAFKA_RUNTIME}, project: ${COMPOSE_PROJECT_NAME}) ==="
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
        if [ "$KAFKA_RUNTIME" = "kraft" ]; then
            # Stop auxiliary + brokers BEFORE controllers so controlled broker shutdown completes
            # while the metadata quorum remains available (WP02.5).
            kiq_compose_timeout "$COMPOSE_UP_TIMEOUT_SECONDS" stop kafka-ui jmx-exporter kafka-1 kafka-2 kafka-3
            kiq_compose_timeout "$COMPOSE_UP_TIMEOUT_SECONDS" stop kafka-controller-1 kafka-controller-2 kafka-controller-3
        else
            kiq_compose_timeout "$COMPOSE_UP_TIMEOUT_SECONDS" stop
        fi
        kiq_log_ok "All services stopped for project '${COMPOSE_PROJECT_NAME}' (containers and data volumes preserved)"
        ;;

    restart)
        kiq_verify_project_identity standard
        kiq_log_info "=== Safe Restart (runtime: ${KAFKA_RUNTIME}, project: ${COMPOSE_PROJECT_NAME}) ==="
        if [ "$KAFKA_RUNTIME" = "kraft" ]; then
            # Full 6-volume identity & metadata audit BEFORE mutating any container (R01)
            if ! kiq_kraft_prepare_identity_and_storage --require-initialized; then
                kiq_log_err "KRaft restart aborted (fail-closed): storage identity verification failed"
                exit 1
            fi
            # Graceful ordered stop (brokers before controllers), then guarded start-cluster with KIQ_KRAFT_ALLOW_INITIAL_FORMAT=false
            kiq_compose_timeout "$COMPOSE_UP_TIMEOUT_SECONDS" stop kafka-ui jmx-exporter kafka-1 kafka-2 kafka-3 >/dev/null 2>&1 || true
            kiq_compose_timeout "$COMPOSE_UP_TIMEOUT_SECONDS" stop kafka-controller-1 kafka-controller-2 kafka-controller-3 >/dev/null 2>&1 || true
            KIQ_KRAFT_ALLOW_INITIAL_FORMAT=false "${SCRIPT_DIR}/start-cluster.sh"
        else
            kiq_compose_timeout "$COMPOSE_UP_TIMEOUT_SECONDS" restart
            kiq_log_ok "Restart complete for project '${COMPOSE_PROJECT_NAME}' (data volumes preserved)"
        fi
        ;;

    down)
        kiq_verify_project_identity standard
        kiq_log_info "=== Removing Containers & Network (runtime: ${KAFKA_RUNTIME}, project: ${COMPOSE_PROJECT_NAME}, volumes PRESERVED) ==="
        if [ "$KAFKA_RUNTIME" = "kraft" ]; then
            kiq_compose_timeout "$COMPOSE_UP_TIMEOUT_SECONDS" stop kafka-ui jmx-exporter kafka-1 kafka-2 kafka-3 >/dev/null 2>&1 || true
        fi
        # Do NOT pass --remove-orphans (WP02.3: never silently remove foreign-mode containers)
        kiq_compose_timeout "$COMPOSE_UP_TIMEOUT_SECONDS" down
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

        # 1. Strict project identity verification (disallows ALLOW_CROSS_DIR_PROJECT bypass,
        # rejects missing working_dir container labels, and distinguishes absent network from failed inspect)
        kiq_verify_project_identity strict

        # If a run manifest or run ID was supplied (integration-test cleanup), validate it strictly (R12)
        MANIFEST_VERIFIED=false
        if [ -n "$RUN_MANIFEST_ARG" ] || [ -n "$RUN_ID_ARG" ]; then
            if ! kiq_verify_run_manifest "$RUN_MANIFEST_ARG" "$RUN_ID_ARG"; then
                kiq_log_err "Purge aborted (fail-closed): current-run ownership manifest verification failed"
                exit 1
            fi
            MANIFEST_VERIFIED=true
        fi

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
        # Also verify positive checkout-bound ownership evidence when containers are already absent (R12):
        #   - Verified containers with working_dir == KIQ_REPO_ROOT, OR
        #   - Valid current-run ownership manifest, OR
        #   - Every volume carries working_dir == KIQ_REPO_ROOT, OR
        #   - Explicit operator --confirm-volume-only (still rejects conflicting working_dir labels!)
        ALL_VOLS_HAVE_WORKDIR=true
        VOL_TARGET_COUNT=0
        if [ -n "$owned_vols" ]; then
            while IFS= read -r v; do
                [ -z "$v" ] && continue
                VOL_TARGET_COUNT=$((VOL_TARGET_COUNT + 1))
                if ! kiq_is_owned_volume "$v"; then
                    kiq_log_err "Purge aborted (fail-closed): volume '${v}' failed ownership verification"
                    exit 1
                fi
                if ! kiq_verify_volume_not_referenced_by_others "$v"; then
                    kiq_log_err "Purge aborted (fail-closed): volume '${v}' is referenced by unrelated container(s)"
                    exit 1
                fi
                vol_wd="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" volume inspect -f '{{index .Labels "com.docker.compose.project.working_dir"}}' "$v" 2>/dev/null || true)"
                if [ "$vol_wd" != "$KIQ_REPO_ROOT" ]; then
                    ALL_VOLS_HAVE_WORKDIR=false
                fi
            done <<< "$owned_vols"
        fi

        if [ "$VOL_TARGET_COUNT" -gt 0 ] && [ "${KIQ_VERIFIED_PROJECT_CONTAINERS:-0}" -eq 0 ] && \
           [ "$MANIFEST_VERIFIED" != "true" ] && [ "$ALL_VOLS_HAVE_WORKDIR" != "true" ] && \
           [ "$CONFIRM_VOLUME_ONLY" != "true" ]; then
            kiq_log_err "Purge aborted (fail-closed): volume-only project '${COMPOSE_PROJECT_NAME}' has ${VOL_TARGET_COUNT} volume(s) but zero containers and no checkout-bound working_dir/manifest evidence."
            kiq_log_err "If you have verified these volumes belong to this checkout (not another checkout with the same project name), re-run with --confirm-volume-only (or CONFIRM_VOLUME_ONLY=true)."
            exit 1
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

        # 5. Remove project containers and network WITHOUT -v or --remove-orphans (bounded)
        if ! kiq_compose_timeout "$COMPOSE_UP_TIMEOUT_SECONDS" down; then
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

        # Remove persisted KRaft identity record ONLY after all verified KRaft volumes are deleted (R08)
        # Fail closed on daemon ID query error, ownership mismatch, or file removal error!
        if [ "$KAFKA_RUNTIME" = "kraft" ]; then
            if ! kiq_kraft_remove_identity_record; then
                kiq_log_err "PARTIAL PURGE FAILURE for project '${COMPOSE_PROJECT_NAME}': removed=${removed_count} volume(s), but persisted KRaft identity record cleanup failed (evidence preserved)"
                exit 1
            fi
        fi

        kiq_log_ok "Purge complete for project '${COMPOSE_PROJECT_NAME}' (runtime=${KAFKA_RUNTIME}, ${removed_count} owned volume(s) removed; unrelated resources untouched)"
        ;;
esac
