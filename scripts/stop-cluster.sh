#!/usr/bin/env bash
# ==============================================================================
# KIQ-PR01 Safe Lifecycle Management (stop / down / purge)
#
# Operations:
#   stop   (default) - Stop project containers; preserve containers & data volumes
#   down             - Remove project containers & network; preserve data volumes
#   purge            - Explicit destructive removal of project-owned volumes ONLY
#                      Requires --confirm-project <exact COMPOSE_PROJECT_NAME>
#                      (or CONFIRM_PROJECT=<exact COMPOSE_PROJECT_NAME>).
#
# Safety guarantees:
#   - Non-interactive (automation-friendly; never prompts on stdin)
#   - stop and down NEVER pass -v / --volumes
#   - purge verifies project identity AND volume ownership labels before removing
#     any volume; never deletes external/shared or unrelated project volumes;
#     never executes docker system prune or docker volume prune.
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
kiq_verify_project_identity

case "$ACTION" in
    stop)
        kiq_log_info "=== Stopping Kafka Cluster (project: ${COMPOSE_PROJECT_NAME}) ==="
        running_ids="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" ps \
            --filter "label=com.docker.compose.project=${COMPOSE_PROJECT_NAME}" \
            --format '{{.ID}}' 2>/dev/null || true)"
        if [ -z "$running_ids" ]; then
            kiq_log_ok "No running containers for project '${COMPOSE_PROJECT_NAME}' (data volumes preserved)"
            exit 0
        fi
        kiq_compose stop
        kiq_log_ok "All services stopped for project '${COMPOSE_PROJECT_NAME}' (containers and data volumes preserved)"
        ;;

    down)
        kiq_log_info "=== Removing Containers & Network (project: ${COMPOSE_PROJECT_NAME}, volumes PRESERVED) ==="
        kiq_compose down --remove-orphans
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

        # Inspect configured volumes to ensure none are external/shared
        cfg_json=""
        if cfg_json="$(kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" config --format json 2>/dev/null)"; then
            ext_vols="$(python3 - "$cfg_json" <<'PYEOF'
import json, sys
data = json.loads(sys.argv[1])
vols = data.get("volumes") or {}
for name, spec in vols.items():
    if isinstance(spec, dict) and spec.get("external"):
        print(name)
PYEOF
            )"
            if [ -n "$ext_vols" ]; then
                kiq_log_err "Purge rejected: external/shared volume(s) detected in configuration: ${ext_vols}"
                exit 1
            fi
        fi

        # Enumerate strictly owned volumes for this exact project
        owned_vols="$(kiq_list_owned_volumes)"
        printf "Target project: %s\n" "$COMPOSE_PROJECT_NAME"
        printf "Repo root:      %s\n" "$KIQ_REPO_ROOT"
        if [ -z "$owned_vols" ]; then
            printf "Owned volumes:  (none found)\n"
        else
            printf "Owned volumes to remove:\n"
            while IFS= read -r v; do
                [ -z "$v" ] && continue
                printf "  - %s\n" "$v"
            done <<< "$owned_vols"
        fi

        # First remove project containers and network WITHOUT -v (so Compose never touches external volumes)
        kiq_compose down --remove-orphans

        # Remove ONLY explicitly verified owned volumes one by one
        removed_count=0
        if [ -n "$owned_vols" ]; then
            while IFS= read -r v; do
                [ -z "$v" ] && continue
                if ! kiq_is_owned_volume "$v"; then
                    kiq_log_err "Refusing to remove unverified/external volume '${v}'"
                    exit 1
                fi
                kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" volume rm "$v" >/dev/null
                removed_count=$((removed_count + 1))
            done <<< "$owned_vols"
        fi

        kiq_log_ok "Purge complete for project '${COMPOSE_PROJECT_NAME}' (${removed_count} owned volume(s) removed; unrelated resources untouched)"
        ;;
esac
