#!/usr/bin/env bash
# ==============================================================================
# KIQ Safe Lifecycle Management (stop / restart / down / purge)
# (PR01 + PR02 + PR02-FIX01 R01/R08 + PR02-FIX02 R10/R11)
#
# Operations:
#   stop    (default) - Stop project containers gracefully; preserve containers & volumes
#   restart           - Safely restart project containers (in KRaft mode: acquires
#                       exclusive lifecycle lock, verifies all 6 volumes & Cluster ID,
#                       performs fail-closed ordered stop brokers -> controllers, then
#                       restarts with KIQ_KRAFT_ALLOW_INITIAL_FORMAT=false)
#   down              - Remove project containers & network; preserve data volumes
#   purge             - Explicit destructive removal of verified project-owned volumes
#                       ONLY. Requires --confirm-project <exact COMPOSE_PROJECT_NAME>
#                       (or CONFIRM_PROJECT=<exact COMPOSE_PROJECT_NAME>).
#
# Safety guarantees (R03, R10, R11):
#   - Non-interactive (automation-friendly; never prompts on stdin)
#   - stop, restart, and down NEVER pass -v / --volumes
#   - KRaft mutations serialize on one daemon+project-scoped exclusive lock
#   - purge validates persisted KRaft identity ownership BEFORE any destructive
#     mutation and revalidates ownership right before volume deletion
#   - Ordered KRaft shutdown skips never-started optional auxiliary services,
#     never suppresses required broker/controller stop failures, and aborts
#     before stopping controllers if broker stop fails
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/runtime.sh
. "${SCRIPT_DIR}/lib/runtime.sh"
# shellcheck source=scripts/lib/kraft-storage.sh
. "${SCRIPT_DIR}/lib/kraft-storage.sh"
# shellcheck source=scripts/lib/environment.sh
. "${SCRIPT_DIR}/lib/environment.sh"
# shellcheck source=scripts/lib/security.sh
. "${SCRIPT_DIR}/lib/security.sh"

_STOP_LOCK_RELEASED=false
on_stop_exit() {
    local rc=$?
    if [ "${_STOP_LOCK_RELEASED:-false}" = "true" ]; then
        return 0
    fi
    _STOP_LOCK_RELEASED=true
    if ! kiq_kraft_release_lifecycle_lock; then
        if [ "$rc" -eq 0 ]; then
            exit 1
        fi
    fi
}
trap 'on_stop_exit' EXIT

ACTION="stop"
CONFIRM_ARG="${CONFIRM_PROJECT:-}"
CONFIRM_VOLUME_ONLY="${CONFIRM_VOLUME_ONLY:-false}"
RUN_MANIFEST_ARG="${KIQ_RUN_MANIFEST_FILE:-}"
RUN_ID_ARG="${KIQ_RUN_ID:-}"
RESTART_CORE_ONLY=false

if [ "$#" -gt 0 ]; then
    case "$1" in
        stop|restart|down|purge)
            ACTION="$1"
            shift
            ;;
        -h|--help)
            cat <<'EOF'
Usage: scripts/stop-cluster.sh [stop|restart|down|purge] [--confirm-project <project>] [--core-only]

Actions:
  stop     Stop project containers gracefully; preserve containers and data volumes (default)
  restart  Safely restart project containers (in KRaft mode, acquires lifecycle lock, verifies
           all 6 volumes & Cluster ID, performs fail-closed ordered stop brokers -> controllers,
           then restarts with KIQ_KRAFT_ALLOW_INITIAL_FORMAT=false)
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
        --core-only)
            RESTART_CORE_ONLY=true
            shift
            ;;
        -h|--help)
            cat <<'EOF'
Usage: scripts/stop-cluster.sh [stop|restart|down|purge] [--confirm-project <project>] [--confirm-volume-only] [--core-only]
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

# Acquire shared daemon+project-scoped exclusive lifecycle lock BEFORE mandatory
# ownership checks and runtime mutation for BOTH zookeeper and kraft modes (R10, F01).
acquire_lifecycle_lock() {
    local op="$1"
    local daemon_id=""
    if ! daemon_id="$(kiq_get_docker_daemon_id)"; then
        kiq_log_err "Lifecycle '${op}' (${KAFKA_RUNTIME}) aborted (fail-closed): cannot query Docker daemon identity to acquire lifecycle lock"
        return 1
    fi
    _KIQ_KRAFT_LOCK_HELD_BY_LIFECYCLE_SCRIPT="true"
    if ! kiq_kraft_acquire_lifecycle_lock "$daemon_id" "$COMPOSE_PROJECT_NAME" "$op"; then
        kiq_log_err "Lifecycle '${op}' (${KAFKA_RUNTIME}) aborted (fail-closed): unable to acquire lifecycle lock for project '${COMPOSE_PROJECT_NAME}'"
        return 1
    fi
    return 0
}

# Fail-closed ordered KRaft shutdown (R11):
#   Stage 1: Stop only optional auxiliary services that actually exist/are running
#            (never fails when core-only deployment has no auxiliary containers).
#   Stage 2: Stop running/existing Kafka brokers (kafka-1..3) while controller
#            quorum is still up. On failure/timeout, ABORT immediately without
#            stopping controllers and preserve full diagnostic output.
#   Stage 3: Stop running/existing KRaft controllers (kafka-controller-1..3).
#            On failure/timeout, preserve diagnostics and return exact nonzero exit.
# Sets KIQ_STOP_SAW_AUX_CONTAINERS=true|false for caller awareness.
KIQ_STOP_SAW_AUX_CONTAINERS="false"
kiq_stop_kraft_ordered() {
    local ps_rows=""
    if ! ps_rows="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" ps -a \
        --filter "label=com.docker.compose.project=${COMPOSE_PROJECT_NAME}" \
        --format '{{.Label "com.docker.compose.service"}}|{{.State}}' 2>&1)"; then
        kiq_log_err "Ordered KRaft shutdown aborted: failed to query project containers: ${ps_rows}"
        return 1
    fi

    local running_aux=""
    local any_aux="false"
    local running_brokers=""
    local running_controllers=""
    local svc state

    for svc in $KIQ_AUX_SERVICES; do
        state="$(printf "%s\n" "$ps_rows" | awk -F'|' -v s="$svc" '$1 == s {print $2; exit}')"
        if [ -n "$state" ]; then
            any_aux="true"
            if [ "$state" = "running" ] || [ "$state" = "restarting" ] || [ "$state" = "paused" ]; then
                running_aux="${running_aux} ${svc}"
            fi
        fi
    done
    KIQ_STOP_SAW_AUX_CONTAINERS="$any_aux"

    for svc in $KIQ_KAFKA_SERVICES; do
        state="$(printf "%s\n" "$ps_rows" | awk -F'|' -v s="$svc" '$1 == s {print $2; exit}')"
        if [ "$state" = "running" ] || [ "$state" = "restarting" ] || [ "$state" = "paused" ]; then
            running_brokers="${running_brokers} ${svc}"
        fi
    done

    for svc in $KIQ_KRAFT_CONTROLLER_SERVICES; do
        state="$(printf "%s\n" "$ps_rows" | awk -F'|' -v s="$svc" '$1 == s {print $2; exit}')"
        if [ "$state" = "running" ] || [ "$state" = "restarting" ] || [ "$state" = "paused" ]; then
            running_controllers="${running_controllers} ${svc}"
        fi
    done

    # Stage 1: Optional auxiliary services (only if actually running)
    if [ -n "$running_aux" ]; then
        local aux_out="" aux_rc=0
        # shellcheck disable=SC2086
        aux_out="$(kiq_compose_timeout "$COMPOSE_UP_TIMEOUT_SECONDS" stop $running_aux 2>&1)" || aux_rc=$?
        if [ "$aux_rc" -ne 0 ]; then
            kiq_log_warn "Optional auxiliary service stop returned exit=${aux_rc} (${running_aux# }): ${aux_out}"
        fi
    fi

    # Stage 2: Required Kafka brokers (fail-closed; abort before controllers if stop fails!)
    if [ -n "$running_brokers" ]; then
        local brk_out="" brk_rc=0
        # shellcheck disable=SC2086
        brk_out="$(kiq_compose_timeout "$COMPOSE_UP_TIMEOUT_SECONDS" stop $running_brokers 2>&1)" || brk_rc=$?
        if [ "$brk_rc" -ne 0 ]; then
            kiq_log_err "Ordered KRaft shutdown FAILED at stage 'broker_stop' (exit=${brk_rc}) for services:${running_brokers}"
            if [ -n "$brk_out" ]; then
                printf "%s\n" "$brk_out" >&2
            fi
            kiq_log_err "Aborting ordered shutdown before stopping controllers to preserve diagnostic state and prevent unsafe quorum interruption."
            return "$brk_rc"
        fi
    fi

    # Stage 3: Required KRaft controllers (only reached if broker stop succeeded; fail-closed)
    if [ -n "$running_controllers" ]; then
        local ctrl_out="" ctrl_rc=0
        # shellcheck disable=SC2086
        ctrl_out="$(kiq_compose_timeout "$COMPOSE_UP_TIMEOUT_SECONDS" stop $running_controllers 2>&1)" || ctrl_rc=$?
        if [ "$ctrl_rc" -ne 0 ]; then
            kiq_log_err "Ordered KRaft shutdown FAILED at stage 'controller_stop' (exit=${ctrl_rc}) for services:${running_controllers}"
            if [ -n "$ctrl_out" ]; then
                printf "%s\n" "$ctrl_out" >&2
            fi
            kiq_log_err "Aborting lifecycle operation; inspect controller container logs and state before retrying."
            return "$ctrl_rc"
        fi
    fi

    return 0
}

case "$ACTION" in
    stop)
        acquire_lifecycle_lock "stop" || exit 1
        kiq_verify_project_identity standard
        stop_daemon_id="$(kiq_get_docker_daemon_id)" || { kiq_log_err "Stop aborted: cannot query Docker daemon identity"; exit 1; }
        kiq_env_enforce_existing_manifest_if_present "$stop_daemon_id" || { kiq_log_err "Stop aborted (fail-closed): environment manifest validation failed"; exit 1; }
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
            stop_rc=0
            kiq_stop_kraft_ordered || stop_rc=$?
            if [ "$stop_rc" -ne 0 ]; then
                exit "$stop_rc"
            fi
        else
            kiq_compose_timeout "$COMPOSE_UP_TIMEOUT_SECONDS" stop
        fi
        kiq_log_ok "All services stopped for project '${COMPOSE_PROJECT_NAME}' (containers and data volumes preserved)"
        ;;

    restart)
        acquire_lifecycle_lock "restart" || exit 1
        kiq_verify_project_identity standard
        stop_daemon_id="$(kiq_get_docker_daemon_id)" || { kiq_log_err "Restart aborted: cannot query Docker daemon identity"; exit 1; }
        kiq_env_enforce_existing_manifest_if_present "$stop_daemon_id" || { kiq_log_err "Restart aborted (fail-closed): environment manifest validation failed"; exit 1; }
        kiq_log_info "=== Safe Restart (runtime: ${KAFKA_RUNTIME}, project: ${COMPOSE_PROJECT_NAME}, core_only: ${RESTART_CORE_ONLY}) ==="
        if [ "$KAFKA_RUNTIME" = "kraft" ]; then
            # Full 6-volume identity & metadata audit BEFORE mutating any container (R01, R10)
            if ! kiq_kraft_prepare_identity_and_storage --require-initialized; then
                kiq_log_err "KRaft restart aborted (fail-closed): storage identity verification failed"
                exit 1
            fi
            # Fail-closed ordered stop (brokers before controllers; aborts on failure, R11)
            stop_rc=0
            kiq_stop_kraft_ordered || stop_rc=$?
            if [ "$stop_rc" -ne 0 ]; then
                kiq_log_err "KRaft restart aborted (fail-closed): ordered shutdown failed (exit=${stop_rc}); start-cluster.sh not invoked"
                exit "$stop_rc"
            fi
            # Nested start-cluster.sh re-enters the parent's verified lifecycle lock (R10, F01)
            if [ "$RESTART_CORE_ONLY" = "true" ]; then
                KIQ_KRAFT_ALLOW_INITIAL_FORMAT=false "${SCRIPT_DIR}/start-cluster.sh" --core-only
            else
                KIQ_KRAFT_ALLOW_INITIAL_FORMAT=false "${SCRIPT_DIR}/start-cluster.sh"
            fi
        else
            if [ "$RESTART_CORE_ONLY" = "true" ]; then
                # Restart ONLY required ZooKeeper + Kafka broker services; never require/start aux (F02)
                # shellcheck disable=SC2086
                kiq_compose_timeout "$COMPOSE_UP_TIMEOUT_SECONDS" restart $KIQ_REQUIRED_SERVICES
            else
                kiq_compose_timeout "$COMPOSE_UP_TIMEOUT_SECONDS" restart
            fi
            kiq_log_ok "Restart complete for project '${COMPOSE_PROJECT_NAME}' (core_only=${RESTART_CORE_ONLY}, data volumes preserved)"
        fi
        ;;

    down)
        acquire_lifecycle_lock "down" || exit 1
        kiq_verify_project_identity standard
        stop_daemon_id="$(kiq_get_docker_daemon_id)" || { kiq_log_err "Down aborted: cannot query Docker daemon identity"; exit 1; }
        kiq_env_enforce_existing_manifest_if_present "$stop_daemon_id" || { kiq_log_err "Down aborted (fail-closed): environment manifest validation failed"; exit 1; }
        kiq_log_info "=== Removing Containers & Network (runtime: ${KAFKA_RUNTIME}, project: ${COMPOSE_PROJECT_NAME}, volumes PRESERVED) ==="
        if [ "$KAFKA_RUNTIME" = "kraft" ]; then
            stop_rc=0
            kiq_stop_kraft_ordered || stop_rc=$?
            if [ "$stop_rc" -ne 0 ]; then
                kiq_log_err "KRaft down aborted (fail-closed): ordered shutdown failed (exit=${stop_rc})"
                exit "$stop_rc"
            fi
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

        # 0. Acquire shared daemon+project exclusive lifecycle lock BEFORE ownership checks & mutation (R10, F01)
        acquire_lifecycle_lock "purge" || exit 1

        # 1. Strict project identity verification (disallows ALLOW_CROSS_DIR_PROJECT bypass,
        # rejects missing working_dir container labels, and distinguishes absent network from failed inspect)
        kiq_verify_project_identity strict

        # 1b. Pre-mutation persisted KRaft identity & environment manifest ownership verification (R10, WP03.1):
        # Reject mismatched checkout, daemon, project, runtime mode, environment relabeling, or
        # unreadable/corrupt records BEFORE any container removal or volume deletion occurs!
        purge_daemon_id="$(kiq_get_docker_daemon_id)" || { kiq_log_err "Purge aborted (fail-closed): cannot query Docker daemon identity"; exit 1; }
        if ! kiq_env_verify_manifest_for_purge "$purge_daemon_id"; then
            kiq_log_err "Purge aborted (fail-closed): environment manifest ownership check failed before mutation (zero destructive operations performed)"
            exit 1
        fi
        # R07: Verify secrets directory ownership BEFORE any destructive mutation
        if ! kiq_sec_verify_secrets_ownership_for_purge "$purge_daemon_id" "$COMPOSE_PROJECT_NAME"; then
            kiq_log_err "Purge aborted (fail-closed): environment secrets ownership verification failed before mutation (zero destructive operations performed)"
            exit 1
        fi
        if [ "$KAFKA_RUNTIME" = "kraft" ]; then
            if ! kiq_kraft_verify_identity_record_ownership; then
                kiq_log_err "Purge aborted (fail-closed): persisted KRaft identity ownership check failed before mutation (zero destructive operations performed)"
                exit 1
            fi
        fi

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

        # 5b. Revalidate cross-mode ownership, persisted identity, & run manifest right before volume deletion (R10, F01)
        if ! kiq_verify_project_identity strict; then
            kiq_log_err "Purge aborted before volume deletion (fail-closed): cross-mode project ownership revalidation failed"
            exit 1
        fi
        if [ "$KAFKA_RUNTIME" = "kraft" ]; then
            if ! kiq_kraft_verify_identity_record_ownership; then
                kiq_log_err "Purge aborted before volume deletion (fail-closed): persisted KRaft identity ownership revalidation failed"
                exit 1
            fi
        fi
        if [ "$MANIFEST_VERIFIED" = "true" ]; then
            if ! kiq_verify_run_manifest "$RUN_MANIFEST_ARG" "$RUN_ID_ARG"; then
                kiq_log_err "Purge aborted before volume deletion (fail-closed): run manifest ownership revalidation failed"
                exit 1
            fi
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
                if ! kiq_verify_volume_not_referenced_by_others "$v"; then
                    kiq_log_err "Refusing to remove volume '${v}': unrelated container reference detected during execution"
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

        # 7. Remove persisted KRaft identity record & environment manifest ONLY after verified volumes are deleted (R08, R10, WP03.1)
        if [ "$KAFKA_RUNTIME" = "kraft" ]; then
            if ! kiq_kraft_remove_identity_record; then
                kiq_log_err "PARTIAL PURGE FAILURE for project '${COMPOSE_PROJECT_NAME}': removed=${removed_count} volume(s), but persisted KRaft identity record cleanup failed (evidence preserved)"
                exit 1
            fi
        fi
        if ! kiq_env_remove_manifest "$purge_daemon_id"; then
            kiq_log_err "PARTIAL PURGE FAILURE for project '${COMPOSE_PROJECT_NAME}': volumes removed, but environment manifest removal failed"
            exit 1
        fi
        # R07: Clean up this exact environment's generated secrets directory fail-closed
        # (re-verifies ownership, never affects sibling environments, propagates cleanup failure)
        if ! kiq_sec_remove_env_secrets_dir "$purge_daemon_id" "$COMPOSE_PROJECT_NAME"; then
            kiq_log_err "PARTIAL PURGE FAILURE for project '${COMPOSE_PROJECT_NAME}': volumes and manifest cleaned, but environment secrets cleanup failed (recovery evidence preserved)"
            exit 1
        fi

        # 8. Explicitly release lifecycle lock and propagate any release failure (R10)
        _STOP_LOCK_RELEASED=true
        if ! kiq_kraft_release_lifecycle_lock; then
            kiq_log_err "PARTIAL PURGE FAILURE for project '${COMPOSE_PROJECT_NAME}': volumes and identity cleaned, but lifecycle lock release failed (manual recovery required)"
            exit 1
        fi

        kiq_log_ok "Purge complete for project '${COMPOSE_PROJECT_NAME}' (runtime=${KAFKA_RUNTIME}, ${removed_count} owned volume(s) removed; unrelated resources untouched)"
        ;;
esac
