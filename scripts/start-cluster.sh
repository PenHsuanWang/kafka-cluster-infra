#!/usr/bin/env bash
# ==============================================================================
# KIQ-PR01 Hardened Kafka Cluster Startup Workflow
#
# Implements the 11-stage fail-closed startup contract:
#   1. Resolve runtime configuration
#   2. Verify Docker daemon and Compose availability
#   3. Validate effective Compose configuration & project identity
#   4. Execute resource and storage preflight
#   5. Start required ZooKeeper services (non-destructive, idempotent)
#   6. Verify ZooKeeper ensemble readiness (1 leader + 2 followers, bounded deadline)
#   7. Start required Kafka brokers (and optional auxiliary services)
#   8. Verify broker registration and Kafka cluster metadata (bounded deadline)
#   9. Verify full strict infrastructure health
#  10. Execute bounded end-to-end readiness probe
#  11. Report final status and effective endpoints
#
# Failure guarantee:
#   - Never prints success banner on failed or timed-out stages
#   - Preserves persistent data volumes and logs (never auto-purges)
#   - Reports exact failed stage, service states, and safe diagnostic commands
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

_START_LOCK_RELEASED=false
on_start_exit() {
    local rc=$?
    if [ "${_START_LOCK_RELEASED:-false}" = "true" ]; then
        return 0
    fi
    _START_LOCK_RELEASED=true
    if ! kiq_kraft_release_lifecycle_lock; then
        if [ "$rc" -eq 0 ]; then
            exit 1
        fi
    fi
}
trap 'on_start_exit' EXIT

CORE_ONLY=false
for arg in "$@"; do
    case "$arg" in
        --core-only) CORE_ONLY=true ;;
        -h|--help)
            cat <<'EOF'
Usage: scripts/start-cluster.sh [--core-only]

Options:
  --core-only  Start only required ZooKeeper (3) and Kafka (3) services
               (skips optional kafka-ui and jmx-exporter)

Environment overrides:
  PROFILE=local-dev|integration|performance|legacy-8g
  ENV_FILE=/path/to/env
  COMPOSE_PROJECT_NAME=<project>
  ZK_STARTUP_TIMEOUT_SECONDS=120
  KAFKA_STARTUP_TIMEOUT_SECONDS=240
  READINESS_PROBE_TIMEOUT_SECONDS=90
EOF
            exit 0
            ;;
        *)
            kiq_log_err "Unknown argument: ${arg}"
            exit 2
            ;;
    esac
done

CURRENT_STAGE="init"

print_failure_diagnostics() {
    local stage="$1"
    local detail="$2"

    printf "\n%b================================================================%b\n" "$KIQ_RED" "$KIQ_NC" >&2
    printf "%bStartup FAILED at stage: %s%b\n" "$KIQ_RED" "$stage" "$KIQ_NC" >&2
    printf "Reason: %s\n" "$detail" >&2
    printf "Data safety: Persistent volumes and container logs have been preserved.\n" >&2

    if [ -n "${COMPOSE_PROJECT_NAME:-}" ] && command -v "${KIQ_DOCKER_BIN:-docker}" >/dev/null 2>&1; then
        printf "\nProject '%s' service states:\n" "$COMPOSE_PROJECT_NAME" >&2
        local ps_out=""
        if ps_out="$(kiq_docker_timeout "${COMMAND_TIMEOUT_SECONDS:-10}" ps -a \
            --filter "label=com.docker.compose.project=${COMPOSE_PROJECT_NAME}" \
            --format '{{.Label "com.docker.compose.service"}}|{{.State}}|{{.Status}}' 2>/dev/null)"; then
            local svc row st status
            for svc in $KIQ_REQUIRED_SERVICES $KIQ_AUX_SERVICES; do
                row="$(printf "%s\n" "$ps_out" | awk -F'|' -v s="$svc" '$1 == s {print $2 "|" $3; exit}')"
                if [ -z "$row" ]; then
                    printf "  - %-14s missing\n" "$svc" >&2
                else
                    IFS='|' read -r st status <<< "$row"
                    printf "  - %-14s state=%-10s status=%s\n" "$svc" "$st" "$status" >&2
                fi
            done
        else
            printf "  (Unable to query Docker daemon for service states)\n" >&2
        fi
        printf "\nSafe next diagnostic commands:\n" >&2
        printf "  COMPOSE_PROJECT_NAME=%s %s/health-check.sh\n" "$COMPOSE_PROJECT_NAME" "$SCRIPT_DIR" >&2
        printf "  docker compose -f %s -p %s logs --tail=50\n" "${KIQ_COMPOSE_FILE:-docker-compose.yml}" "$COMPOSE_PROJECT_NAME" >&2
    fi
    printf "%b================================================================%b\n" "$KIQ_RED" "$KIQ_NC" >&2
}

fail_stage() {
    local stage="$1"
    local detail="$2"
    local code="${3:-1}"
    print_failure_diagnostics "$stage" "$detail"
    exit "$code"
}

# Wait helper for ZooKeeper ensemble readiness (1 leader + 2 followers = 3/3)
wait_for_zookeeper_ensemble() {
    local timeout_sec="$1"
    local interval_sec="$2"
    local deadline=$(($(date +%s) + timeout_sec))

    while true; do
        local zk_ready=0
        local zk_leaders=0
        local zk_followers=0
        local i svc srvr_out mode

        for i in 1 2 3; do
            svc="zookeeper-${i}"
            local rem=$((deadline - $(date +%s)))
            if [ "$rem" -le 0 ]; then
                return 1
            fi
            local cmd_t="$COMMAND_TIMEOUT_SECONDS"
            if [ "$rem" -lt "$cmd_t" ]; then
                cmd_t="$rem"
            fi

            if srvr_out="$(kiq_compose_timeout "$cmd_t" exec -T "$svc" sh -c "echo srvr | nc localhost 2181" 2>/dev/null)"; then
                mode="$(printf "%s\n" "$srvr_out" | awk -F': ' '/^Mode:/ {gsub(/\r/, "", $2); print $2; exit}')"
                if [ "$mode" = "leader" ]; then
                    zk_leaders=$((zk_leaders + 1))
                    zk_ready=$((zk_ready + 1))
                elif [ "$mode" = "follower" ]; then
                    zk_followers=$((zk_followers + 1))
                    zk_ready=$((zk_ready + 1))
                fi
            fi
        done

        if [ "$zk_ready" -eq 3 ] && [ "$zk_leaders" -eq 1 ] && [ "$zk_followers" -eq 2 ]; then
            return 0
        fi

        if [ "$(date +%s)" -ge "$deadline" ]; then
            return 124
        fi
        local rem_sleep=$((deadline - $(date +%s)))
        if [ "$rem_sleep" -le 0 ]; then
            return 124
        fi
        local sleep_for="$interval_sec"
        if [ "$rem_sleep" -lt "$sleep_for" ]; then
            sleep_for="$rem_sleep"
        fi
        sleep "$sleep_for"
    done
}

# Wait helper for KRaft 3-voter controller metadata quorum (IDs 101, 102, 103) (WP02.5)
wait_for_kraft_quorum() {
    local timeout_sec="$1"
    local interval_sec="$2"
    local expected_cid="$3"
    local deadline=$(($(date +%s) + timeout_sec))

    while true; do
        local ctrl_ready=0
        local ref_leader=""
        local i svc status_out parsed_ok

        for i in 1 2 3; do
            svc="kafka-controller-${i}"
            local rem=$((deadline - $(date +%s)))
            if [ "$rem" -le 0 ]; then
                return 124
            fi
            local cmd_t="$COMMAND_TIMEOUT_SECONDS"
            if [ "$rem" -lt "$cmd_t" ]; then
                cmd_t="$rem"
            fi

            local ctrl_ep="localhost:9093"
            local -a ctrl_sec_args=()
            if [ "${KAFKA_SECURITY_MODE:-plaintext}" = "sasl_ssl" ]; then
                ctrl_ep="${svc}:9093"
                ctrl_sec_args=(--command-config /etc/kafka/secrets/controller-admin.properties)
            fi
            if status_out="$(kiq_compose_timeout "$cmd_t" exec -T "$svc" \
                kafka-metadata-quorum --bootstrap-controller "$ctrl_ep" ${ctrl_sec_args[@]+"${ctrl_sec_args[@]}"} describe --status 2>&1)"; then
                if parsed_ok="$(python3 -c '
import json, re, sys
raw, exp_cid = sys.argv[1], sys.argv[2]
if re.search(r"\b(ERROR|Exception|Timed out|Disconnect|Error while executing)\b", raw):
    sys.exit(1)
kv = {}
for line in raw.splitlines():
    if ":" in line:
        k, v = line.split(":", 1)
        kv[k.strip()] = v.strip()
cid = kv.get("ClusterId", "")
leader_s = kv.get("LeaderId", "")
voters_s = kv.get("CurrentVoters", "")
if not cid or (exp_cid and cid != exp_cid):
    sys.exit(1)
try:
    leader = int(leader_s)
except ValueError:
    sys.exit(1)
if leader not in (101, 102, 103):
    sys.exit(1)
voters = []
try:
    parsed_v = json.loads(voters_s)
    for item in parsed_v:
        if isinstance(item, int):
            voters.append(item)
        elif isinstance(item, dict) and "id" in item:
            voters.append(int(item["id"]))
except Exception:
    voters = [int(x) for x in re.findall(r"\b([0-9]+)\b", voters_s)]
if sorted(set(voters)) != [101, 102, 103]:
    sys.exit(1)
print(leader)
' "$status_out" "$expected_cid" 2>/dev/null)"; then
                    if [ -z "$ref_leader" ]; then
                        ref_leader="$parsed_ok"
                    fi
                    if [ "$parsed_ok" = "$ref_leader" ]; then
                        ctrl_ready=$((ctrl_ready + 1))
                    fi
                fi
            fi
        done

        if [ "$ctrl_ready" -eq 3 ] && [ -n "$ref_leader" ]; then
            return 0
        fi

        if [ "$(date +%s)" -ge "$deadline" ]; then
            return 124
        fi
        local rem_sleep=$((deadline - $(date +%s)))
        if [ "$rem_sleep" -le 0 ]; then
            return 124
        fi
        local sleep_for="$interval_sec"
        if [ "$rem_sleep" -lt "$sleep_for" ]; then
            sleep_for="$rem_sleep"
        fi
        sleep "$sleep_for"
    done
}

# Wait helper for Kafka broker registration (all 3 brokers reachable & IDs 1,2,3 registered)
wait_for_kafka_brokers() {
    local timeout_sec="$1"
    local interval_sec="$2"
    local deadline=$(($(date +%s) + timeout_sec))

    while true; do
        local kafka_ready=0
        local all_ids=""
        local i svc port api_out ids

        for i in 1 2 3; do
            svc="kafka-${i}"
            port=$((19091 + i))
            local rem=$((deadline - $(date +%s)))
            if [ "$rem" -le 0 ]; then
                return 124
            fi
            local cmd_t="$COMMAND_TIMEOUT_SECONDS"
            if [ "$rem" -lt "$cmd_t" ]; then
                cmd_t="$rem"
            fi

            local brk_ep="localhost:${port}"
            local -a brk_sec_args=()
            if [ "${KAFKA_SECURITY_MODE:-plaintext}" = "sasl_ssl" ]; then
                brk_ep="${svc}:${port}"
                brk_sec_args=(--command-config /etc/kafka/secrets/broker-admin.properties)
            fi
            if api_out="$(kiq_compose_timeout "$cmd_t" exec -T "$svc" kafka-broker-api-versions --bootstrap-server "$brk_ep" ${brk_sec_args[@]+"${brk_sec_args[@]}"} 2>/dev/null)"; then
                ids="$(printf "%s\n" "$api_out" | awk 'match($0, /\(id: ([0-9]+)/) { s=substr($0, RSTART+5, RLENGTH-5); print s }' | sort -nu | tr '\n' ' ')"
                if [ -n "$ids" ]; then
                    kafka_ready=$((kafka_ready + 1))
                    all_ids="${all_ids} ${ids}"
                fi
            fi
        done

        local id_ok=true
        local expected
        for expected in 1 2 3; do
            case " ${all_ids} " in
                *" ${expected} "*) ;;
                *) id_ok=false ;;
            esac
        done

        if [ "$kafka_ready" -eq 3 ] && [ "$id_ok" = "true" ]; then
            return 0
        fi

        if [ "$(date +%s)" -ge "$deadline" ]; then
            return 124
        fi
        local rem_sleep=$((deadline - $(date +%s)))
        if [ "$rem_sleep" -le 0 ]; then
            return 124
        fi
        local sleep_for="$interval_sec"
        if [ "$rem_sleep" -lt "$sleep_for" ]; then
            sleep_for="$rem_sleep"
        fi
        sleep "$sleep_for"
    done
}

printf "%b=== KIQ Hardened Kafka Cluster Startup ===%b\n\n" "$KIQ_BLUE" "$KIQ_NC"

# Stage 1: Resolve runtime mode & configuration
CURRENT_STAGE="1.config_resolution"
kiq_log_info "[Stage 1] Resolving runtime configuration..."
kiq_load_runtime_config || fail_stage "$CURRENT_STAGE" "Failed to load runtime configuration"
kiq_validate_config || fail_stage "$CURRENT_STAGE" "Runtime configuration failed contract validation"
kiq_log_ok "Configuration resolved (runtime=${KAFKA_RUNTIME}, project=${COMPOSE_PROJECT_NAME}, profile=${RESOURCE_PROFILE}, kafka=${KIQ_EFFECTIVE_KAFKA_VERSION})"

# Stage 2: Verify Docker daemon and Compose availability
CURRENT_STAGE="2.docker_and_compose"
kiq_log_info "[Stage 2] Verifying Docker daemon and Compose CLI..."
kiq_detect_compose_cmd || fail_stage "$CURRENT_STAGE" "Docker Compose v2+ is not available"
kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" info >/dev/null 2>&1 || fail_stage "$CURRENT_STAGE" "Docker daemon is not reachable"
kiq_log_ok "Docker daemon reachable; Compose CLI=${KIQ_COMPOSE_MODE} (${KIQ_COMPOSE_VERSION})"

# Stage 3: Acquire shared daemon+project-scoped lifecycle lock BEFORE ownership checks
# and runtime mutation so concurrent ZooKeeper and KRaft operations against the same
# Compose project cannot race (R10, F01).
CURRENT_STAGE="3.lifecycle_lock"
kiq_log_info "[Stage 3] Acquiring project lifecycle lock and validating Compose & cross-mode ownership..."
lifecycle_daemon_id=""
lifecycle_daemon_id="$(kiq_get_docker_daemon_id)" || fail_stage "$CURRENT_STAGE" "Cannot acquire project lifecycle lock: Docker daemon identity unavailable"
_KIQ_KRAFT_LOCK_HELD_BY_LIFECYCLE_SCRIPT="true"
kiq_kraft_acquire_lifecycle_lock "$lifecycle_daemon_id" "$COMPOSE_PROJECT_NAME" "start" || fail_stage "$CURRENT_STAGE" "Failed to acquire project lifecycle lock (concurrent operation or stale lock)"

CURRENT_STAGE="3.compose_validation"
# R03: Verify project & cross-mode ownership BEFORE mutating environment manifest or secrets!
kiq_verify_project_identity || fail_stage "$CURRENT_STAGE" "Project or cross-mode ownership verification failed before environment mutation"

# Prepare or validate persistent environment manifest under the lock (R03: rejects silent adoption,
# relabeling, security downgrade, malformed sibling manifests, and foreign KRaft Cluster ID)
kiq_env_prepare_manifest "$lifecycle_daemon_id" "" "true" || fail_stage "$CURRENT_STAGE" "Environment manifest validation or cross-environment isolation check failed"

# Secure KRaft mode prepares/validates TLS & secret material BEFORE Compose validation & startup (WP03.3, R04)
# and defaults to core-only (no unauthenticated auxiliary UI/JMX started by default; WP03.8, EC15)
if [ "${KAFKA_SECURITY_MODE:-plaintext}" = "sasl_ssl" ]; then
    CORE_ONLY=true
    KIQ_ENV_SECRETS_DIR="$(kiq_sec_env_secrets_dir "$lifecycle_daemon_id" "$COMPOSE_PROJECT_NAME")"
    export KIQ_ENV_SECRETS_DIR
    sec_policy_path="${KIQ_PRINCIPALS_POLICY_FILE}"
    [ ! -f "$sec_policy_path" ] && [ -f "${KIQ_REPO_ROOT}/${sec_policy_path}" ] && sec_policy_path="${KIQ_REPO_ROOT}/${sec_policy_path}"
    sec_policy_json="$(kiq_sec_parse_principals_policy "$sec_policy_path")" || fail_stage "$CURRENT_STAGE" "Invalid principals policy '${KIQ_PRINCIPALS_POLICY_FILE}'"
    kiq_sec_generate_environment_material "$KIQ_ENV_SECRETS_DIR" "$lifecycle_daemon_id" "$COMPOSE_PROJECT_NAME" "false" "$sec_policy_json" || fail_stage "$CURRENT_STAGE" "Failed to prepare environment TLS/security material"
    kiq_sec_validate_environment_security "$KIQ_ENV_SECRETS_DIR" "$lifecycle_daemon_id" "$COMPOSE_PROJECT_NAME" || fail_stage "$CURRENT_STAGE" "Environment TLS/security material failed validation"
fi

kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" config --quiet || fail_stage "$CURRENT_STAGE" "Effective Compose configuration is invalid"
kiq_log_ok "Lifecycle lock acquired; Compose configuration and cross-mode project ownership verified"

# Stage 4: Execute resource and storage preflight (propagate --core-only consistently, R05)
CURRENT_STAGE="4.preflight"
kiq_log_info "[Stage 4] Executing resource and storage preflight..."
if [ "$CORE_ONLY" = "true" ]; then
    "${SCRIPT_DIR}/preflight.sh" --core-only || fail_stage "$CURRENT_STAGE" "Preflight checks (--core-only) reported FATAL/BLOCKED condition(s)"
else
    "${SCRIPT_DIR}/preflight.sh" || fail_stage "$CURRENT_STAGE" "Preflight checks reported FATAL/BLOCKED condition(s)"
fi
kiq_log_ok "Preflight checks passed"

if [ "$KAFKA_RUNTIME" = "kraft" ]; then
    # --------------------------------------------------------------------------
    # Modern Dedicated KRaft Startup Sequence (WP02.5 + R10/F01 shared lock)
    # --------------------------------------------------------------------------
    CURRENT_STAGE="5.kraft_identity_storage"
    kiq_log_info "[Stage 5] Verifying/initializing persistent KRaft Cluster ID and storage under lifecycle lock..."
    kiq_verify_project_identity || fail_stage "$CURRENT_STAGE" "Cross-mode project ownership revalidation failed under lock"
    kiq_kraft_prepare_identity_and_storage || fail_stage "$CURRENT_STAGE" "KRaft persistent identity or storage safety verification failed"
    # R03: Verify prepared KRaft Cluster ID matches existing environment manifest BEFORE starting any container!
    kiq_env_enforce_existing_manifest_if_present "$lifecycle_daemon_id" "$KRAFT_CLUSTER_ID" || fail_stage "$CURRENT_STAGE" "Environment manifest Cluster ID mismatch detected before container startup"
    kiq_log_ok "KRaft Cluster ID verified (cluster_id=${KRAFT_CLUSTER_ID}, first_init=${KIQ_KRAFT_FIRST_INIT})"

    CURRENT_STAGE="6.start_kraft_controllers"
    kiq_log_info "[Stage 6] Starting dedicated KRaft controllers (kafka-controller-1..3, timeout=${COMPOSE_UP_TIMEOUT_SECONDS}s)..."
    up_rc=0
    kiq_compose_timeout "$COMPOSE_UP_TIMEOUT_SECONDS" up -d kafka-controller-1 kafka-controller-2 kafka-controller-3 || up_rc=$?
    if [ "$up_rc" -eq 124 ]; then
        fail_stage "$CURRENT_STAGE" "TIMEOUT: 'docker compose up -d kafka-controller-1..3' exceeded ${COMPOSE_UP_TIMEOUT_SECONDS}s" 124
    elif [ "$up_rc" -ne 0 ]; then
        fail_stage "$CURRENT_STAGE" "Failed to start KRaft controller services (exit=${up_rc})"
    fi
    kiq_log_ok "KRaft controller services started/reconciled"

    CURRENT_STAGE="7.verify_kraft_quorum"
    kiq_log_info "[Stage 7] Waiting for 3-voter KRaft metadata quorum (timeout=${KRAFT_CONTROLLER_STARTUP_TIMEOUT_SECONDS}s)..."
    q_rc=0
    wait_for_kraft_quorum "$KRAFT_CONTROLLER_STARTUP_TIMEOUT_SECONDS" "$READINESS_POLL_INTERVAL_SECONDS" "$KRAFT_CLUSTER_ID" || q_rc=$?
    if [ "$q_rc" -ne 0 ]; then
        fail_stage "$CURRENT_STAGE" "TIMEOUT: KRaft controller quorum (voters 101, 102, 103; cluster=${KRAFT_CLUSTER_ID}) did not reach 3/3 ready within ${KRAFT_CONTROLLER_STARTUP_TIMEOUT_SECONDS}s" "$q_rc"
    fi
    kiq_log_ok "KRaft metadata quorum ready (voters 101, 102, 103)"

    CURRENT_STAGE="8.start_kafka_brokers"
    kiq_log_info "[Stage 8] Starting dedicated Kafka brokers (kafka-1..3, timeout=${COMPOSE_UP_TIMEOUT_SECONDS}s)..."
    up_rc=0
    kiq_compose_timeout "$COMPOSE_UP_TIMEOUT_SECONDS" up -d kafka-1 kafka-2 kafka-3 || up_rc=$?
    if [ "$up_rc" -eq 124 ]; then
        fail_stage "$CURRENT_STAGE" "TIMEOUT: 'docker compose up -d kafka-1..3' exceeded ${COMPOSE_UP_TIMEOUT_SECONDS}s" 124
    elif [ "$up_rc" -ne 0 ]; then
        fail_stage "$CURRENT_STAGE" "Failed to start Kafka brokers (exit=${up_rc})"
    fi
    kiq_log_ok "Kafka broker services started/reconciled"

    CURRENT_STAGE="9.verify_kafka_brokers"
    kiq_log_info "[Stage 9] Waiting for all 3 Kafka brokers (IDs 1, 2, 3) to register (timeout=${KAFKA_STARTUP_TIMEOUT_SECONDS}s)..."
    k_rc=0
    wait_for_kafka_brokers "$KAFKA_STARTUP_TIMEOUT_SECONDS" "$READINESS_POLL_INTERVAL_SECONDS" || k_rc=$?
    if [ "$k_rc" -ne 0 ]; then
        fail_stage "$CURRENT_STAGE" "TIMEOUT: All 3 Kafka brokers (IDs 1, 2, 3) did not become ready within ${KAFKA_STARTUP_TIMEOUT_SECONDS}s" "$k_rc"
    fi
    kiq_log_ok "All 3 Kafka brokers registered and responding"

    CURRENT_STAGE="10.confirm_kraft_storage"
    kiq_log_info "[Stage 10] Confirming persistent KRaft node metadata across all 6 volumes..."
    kiq_kraft_confirm_initialized || fail_stage "$CURRENT_STAGE" "Post-init verification of KRaft meta.properties failed"
    # R03: Record verified Cluster ID while keeping state=initializing until ACL bootstrap, strict health & readiness pass
    if [ "${KIQ_KRAFT_FIRST_INIT:-false}" = "true" ]; then
        kiq_env_finalize_manifest "$lifecycle_daemon_id" "$KRAFT_CLUSTER_ID" "initializing" || fail_stage "$CURRENT_STAGE" "Failed to record verified Cluster ID in environment manifest"
    fi
    kiq_log_ok "All 6 KRaft volumes verified with consistent cluster.id and node.id"

    if [ "${KAFKA_SECURITY_MODE:-plaintext}" = "sasl_ssl" ]; then
        CURRENT_STAGE="10b.acl_bootstrap"
        kiq_log_info "[Stage 10b] Idempotently provisioning SCRAM-SHA-512 principals and StandardAuthorizer ACLs..."
        "${SCRIPT_DIR}/acl-bootstrap.sh" --apply || fail_stage "$CURRENT_STAGE" "Secure principal/ACL provisioning failed"
        kiq_log_ok "SCRAM principals and least-privilege ACLs provisioned"
    fi

    CURRENT_STAGE="11.strict_health"
    kiq_log_info "[Stage 11] Running strict KRaft cluster health qualification..."
    health_timeout=$((COMMAND_TIMEOUT_SECONDS * 6))
    health_json=""
    health_rc=0
    health_json="$(kiq_run_with_timeout "$health_timeout" "${SCRIPT_DIR}/health-check.sh" --json)" || health_rc=$?
    if [ "$health_rc" -eq 124 ]; then
        fail_stage "$CURRENT_STAGE" "TIMEOUT: Strict cluster health qualification exceeded ${health_timeout}s" 124
    elif [ "$health_rc" -ne 0 ]; then
        fail_stage "$CURRENT_STAGE" "Strict cluster health qualification did not return HEALTHY (exit=${health_rc})"
    fi
    ESTABLISHED_CLUSTER_ID="$(python3 -c 'import json, sys; print((json.loads(sys.argv[1]).get("cluster_id") or "").strip())' "$health_json" 2>/dev/null || true)"
    if [ -z "$ESTABLISHED_CLUSTER_ID" ] || [ "$ESTABLISHED_CLUSTER_ID" != "$KRAFT_CLUSTER_ID" ]; then
        fail_stage "$CURRENT_STAGE" "Strict health Cluster ID ('${ESTABLISHED_CLUSTER_ID:-empty}') does not match expected KRaft Cluster ID '${KRAFT_CLUSTER_ID}'"
    fi
    kiq_log_ok "Strict KRaft cluster health qualification passed (HEALTHY, cluster_id=${ESTABLISHED_CLUSTER_ID})"

    CURRENT_STAGE="12.readiness_probe"
    kiq_log_info "[Stage 12] Executing bounded end-to-end readiness probe (timeout=${READINESS_PROBE_TIMEOUT_SECONDS}s)..."
    probe_outer_timeout=$((READINESS_PROBE_TIMEOUT_SECONDS + COMMAND_TIMEOUT_SECONDS + 10))
    probe_rc=0
    kiq_run_with_timeout "$probe_outer_timeout" "${SCRIPT_DIR}/readiness-probe.sh" \
        --mode internal \
        --expected-cluster-id "$ESTABLISHED_CLUSTER_ID" || probe_rc=$?
    if [ "$probe_rc" -eq 124 ]; then
        fail_stage "$CURRENT_STAGE" "TIMEOUT: End-to-end readiness probe exceeded outer bound (${probe_outer_timeout}s)" 124
    elif [ "$probe_rc" -ne 0 ]; then
        fail_stage "$CURRENT_STAGE" "End-to-end readiness probe failed (exit=${probe_rc})"
    fi
    kiq_log_ok "End-to-end readiness probe passed"

    # R03: Finalize environment manifest state=initialized ONLY after ALL security bootstrap,
    # ACL provisioning, strict health, and end-to-end readiness verification succeed.
    kiq_env_finalize_manifest "$lifecycle_daemon_id" "$ESTABLISHED_CLUSTER_ID" "initialized" || fail_stage "$CURRENT_STAGE" "Failed to finalize environment manifest as initialized"

    CURRENT_STAGE="13.auxiliary_services"
    if [ "$CORE_ONLY" = "false" ]; then
        kiq_log_info "[Stage 13] Starting optional auxiliary services (kafka-ui, jmx-exporter)..."
        aux_rc=0
        kiq_compose_timeout "$COMPOSE_UP_TIMEOUT_SECONDS" up -d kafka-ui jmx-exporter || aux_rc=$?
        if [ "$aux_rc" -ne 0 ]; then
            kiq_log_warn "Auxiliary services encountered a startup error (exit=${aux_rc}); core Kafka data-plane remains HEALTHY."
        else
            kiq_log_ok "Optional auxiliary services started/reconciled"
        fi
    fi

    CURRENT_STAGE="14.report"
    printf "\n%b=== KRaft Cluster Ready (Project: %s) ===%b\n\n" "$KIQ_GREEN" "$COMPOSE_PROJECT_NAME" "$KIQ_NC"
    kiq_print_context_summary
    printf "\nEffective Endpoints:\n"
    local_proto="PLAINTEXT"
    [ "${KAFKA_SECURITY_MODE:-plaintext}" = "sasl_ssl" ] && local_proto="SASL_SSL"
    printf "  Kafka External (%s): %s:%s, %s:%s, %s:%s (host bind: %s)\n" \
        "$local_proto" \
        "$EXTERNAL_KAFKA_1_HOST" "$EXTERNAL_KAFKA_1_PORT" \
        "$EXTERNAL_KAFKA_2_HOST" "$EXTERNAL_KAFKA_2_PORT" \
        "$EXTERNAL_KAFKA_3_HOST" "$EXTERNAL_KAFKA_3_PORT" \
        "$KAFKA_EXTERNAL_BIND_ADDRESS"
    printf "  Kafka Internal (Docker):    kafka-1:19092, kafka-2:19093, kafka-3:19094\n"
    printf "  KRaft Controllers (int):    101@kafka-controller-1:9093, 102@kafka-controller-2:9093, 103@kafka-controller-3:9093 (not published)\n"
    printf "  Kafka UI (optional):        http://%s:%s\n" "$LOCAL_ADMIN_BIND_ADDRESS" "$KAFKA_UI_HOST_PORT"
    printf "  JMX Exporter (optional):    http://%s:%s/metrics\n" "$LOCAL_ADMIN_BIND_ADDRESS" "$JMX_EXPORTER_HOST_PORT"
    printf "\nNext commands:\n"
    printf "  KAFKA_RUNTIME=kraft make health\n"
    printf "  KAFKA_RUNTIME=kraft make quorum\n"
    printf "  KAFKA_RUNTIME=kraft make readiness\n"
    printf "  KAFKA_RUNTIME=kraft make topics\n"
    exit 0
fi

# ------------------------------------------------------------------------------
# Legacy ZooKeeper Startup Sequence (KIQ-PR01 preserved)
# ------------------------------------------------------------------------------
# Stage 5: Revalidate cross-mode ownership under lock & start required ZooKeeper services (idempotent & bounded; F01)
CURRENT_STAGE="5.start_zookeeper"
kiq_verify_project_identity || fail_stage "$CURRENT_STAGE" "Cross-mode project ownership revalidation failed under lock"
kiq_log_info "[Stage 5/11] Starting ZooKeeper ensemble (zookeeper-1..3, timeout=${COMPOSE_UP_TIMEOUT_SECONDS}s)..."
up_rc=0
kiq_compose_timeout "$COMPOSE_UP_TIMEOUT_SECONDS" up -d zookeeper-1 zookeeper-2 zookeeper-3 || up_rc=$?
if [ "$up_rc" -eq 124 ]; then
    fail_stage "$CURRENT_STAGE" "TIMEOUT: 'docker compose up -d zookeeper-1..3' exceeded ${COMPOSE_UP_TIMEOUT_SECONDS}s" 124
elif [ "$up_rc" -ne 0 ]; then
    fail_stage "$CURRENT_STAGE" "Failed to start ZooKeeper services (exit=${up_rc})"
fi
kiq_log_ok "ZooKeeper services started/reconciled"

# Stage 6: Verify ZooKeeper ensemble readiness
CURRENT_STAGE="6.verify_zookeeper"
kiq_log_info "[Stage 6/11] Waiting for ZooKeeper ensemble quorum (timeout=${ZK_STARTUP_TIMEOUT_SECONDS}s)..."
zk_rc=0
wait_for_zookeeper_ensemble "$ZK_STARTUP_TIMEOUT_SECONDS" "$READINESS_POLL_INTERVAL_SECONDS" || zk_rc=$?
if [ "$zk_rc" -ne 0 ]; then
    fail_stage "$CURRENT_STAGE" "TIMEOUT: ZooKeeper ensemble did not reach 3/3 ready (1 leader + 2 followers) within ${ZK_STARTUP_TIMEOUT_SECONDS}s" "$zk_rc"
fi
kiq_log_ok "ZooKeeper ensemble ready (1 leader + 2 followers)"

# Stage 7: Start required Kafka brokers (bounded; plus optional auxiliary services)
CURRENT_STAGE="7.start_kafka"
kiq_log_info "[Stage 7/11] Starting Kafka brokers (kafka-1..3, timeout=${COMPOSE_UP_TIMEOUT_SECONDS}s)..."
up_rc=0
kiq_compose_timeout "$COMPOSE_UP_TIMEOUT_SECONDS" up -d kafka-1 kafka-2 kafka-3 || up_rc=$?
if [ "$up_rc" -eq 124 ]; then
    fail_stage "$CURRENT_STAGE" "TIMEOUT: 'docker compose up -d kafka-1..3' exceeded ${COMPOSE_UP_TIMEOUT_SECONDS}s" 124
elif [ "$up_rc" -ne 0 ]; then
    fail_stage "$CURRENT_STAGE" "Failed to start Kafka brokers (exit=${up_rc})"
fi
if [ "$CORE_ONLY" = "false" ]; then
    kiq_log_info "  Starting auxiliary services (kafka-ui, jmx-exporter)..."
    aux_rc=0
    kiq_compose_timeout "$COMPOSE_UP_TIMEOUT_SECONDS" up -d kafka-ui jmx-exporter || aux_rc=$?
    if [ "$aux_rc" -ne 0 ]; then
        kiq_log_warn "Auxiliary services encountered a startup error (exit=${aux_rc}); continuing core Kafka qualification."
    fi
fi
kiq_log_ok "Kafka broker services started/reconciled"

# Stage 8: Verify broker registration and Kafka cluster metadata
CURRENT_STAGE="8.verify_kafka_brokers"
kiq_log_info "[Stage 8/11] Waiting for all 3 Kafka brokers to register (timeout=${KAFKA_STARTUP_TIMEOUT_SECONDS}s)..."
k_rc=0
wait_for_kafka_brokers "$KAFKA_STARTUP_TIMEOUT_SECONDS" "$READINESS_POLL_INTERVAL_SECONDS" || k_rc=$?
if [ "$k_rc" -ne 0 ]; then
    fail_stage "$CURRENT_STAGE" "TIMEOUT: All 3 Kafka brokers (IDs 1, 2, 3) did not become ready within ${KAFKA_STARTUP_TIMEOUT_SECONDS}s" "$k_rc"
fi
kiq_log_ok "All 3 Kafka brokers registered and responding"

# Stage 9: Verify full infrastructure health (bounded) and extract Cluster ID for probe binding (R05)
CURRENT_STAGE="9.strict_health"
kiq_log_info "[Stage 9/11] Running strict cluster health qualification..."
health_timeout=$((COMMAND_TIMEOUT_SECONDS * 6))
health_json=""
health_rc=0
health_json="$(kiq_run_with_timeout "$health_timeout" "${SCRIPT_DIR}/health-check.sh" --json)" || health_rc=$?
if [ "$health_rc" -eq 124 ]; then
    fail_stage "$CURRENT_STAGE" "TIMEOUT: Strict cluster health qualification exceeded ${health_timeout}s" 124
elif [ "$health_rc" -ne 0 ]; then
    fail_stage "$CURRENT_STAGE" "Strict cluster health qualification did not return HEALTHY (exit=${health_rc})"
fi
ESTABLISHED_CLUSTER_ID="$(python3 -c 'import json, sys; print((json.loads(sys.argv[1]).get("cluster_id") or "").strip())' "$health_json" 2>/dev/null || true)"
if [ -z "$ESTABLISHED_CLUSTER_ID" ]; then
    fail_stage "$CURRENT_STAGE" "Strict health succeeded but failed to extract Cluster ID for readiness probe binding"
fi
kiq_log_ok "Strict cluster health qualification passed (HEALTHY, cluster_id=${ESTABLISHED_CLUSTER_ID})"

# Stage 10: Execute end-to-end readiness probe bound to established Cluster ID (R04, R05)
CURRENT_STAGE="10.readiness_probe"
kiq_log_info "[Stage 10/11] Executing bounded end-to-end readiness probe (timeout=${READINESS_PROBE_TIMEOUT_SECONDS}s)..."
probe_outer_timeout=$((READINESS_PROBE_TIMEOUT_SECONDS + COMMAND_TIMEOUT_SECONDS + 10))
probe_rc=0
kiq_run_with_timeout "$probe_outer_timeout" "${SCRIPT_DIR}/readiness-probe.sh" \
    --mode internal \
    --expected-cluster-id "$ESTABLISHED_CLUSTER_ID" || probe_rc=$?
if [ "$probe_rc" -eq 124 ]; then
    fail_stage "$CURRENT_STAGE" "TIMEOUT: End-to-end readiness probe exceeded outer bound (${probe_outer_timeout}s)" 124
elif [ "$probe_rc" -ne 0 ]; then
    fail_stage "$CURRENT_STAGE" "End-to-end readiness probe failed (exit=${probe_rc})"
fi
kiq_log_ok "End-to-end readiness probe passed"

# Stage 11: Report final status and effective endpoints
CURRENT_STAGE="11.report"
printf "\n%b=== Cluster Ready (Project: %s) ===%b\n\n" "$KIQ_GREEN" "$COMPOSE_PROJECT_NAME" "$KIQ_NC"
kiq_print_context_summary
printf "\nEffective Endpoints:\n"
printf "  Kafka External (PLAINTEXT): %s:%s, %s:%s, %s:%s (host bind: %s)\n" \
    "$EXTERNAL_KAFKA_1_HOST" "$EXTERNAL_KAFKA_1_PORT" \
    "$EXTERNAL_KAFKA_2_HOST" "$EXTERNAL_KAFKA_2_PORT" \
    "$EXTERNAL_KAFKA_3_HOST" "$EXTERNAL_KAFKA_3_PORT" \
    "$KAFKA_EXTERNAL_BIND_ADDRESS"
printf "  Kafka Internal (Docker):    kafka-1:19092, kafka-2:19093, kafka-3:19094\n"
printf "  Kafka UI (optional):        http://%s:%s\n" "$LOCAL_ADMIN_BIND_ADDRESS" "$KAFKA_UI_HOST_PORT"
printf "  JMX Exporter (optional):    http://%s:%s/metrics\n" "$LOCAL_ADMIN_BIND_ADDRESS" "$JMX_EXPORTER_HOST_PORT"
printf "  ZooKeeper (local admin):    %s:%s, %s:%s, %s:%s\n" \
    "$LOCAL_ADMIN_BIND_ADDRESS" "$ZK_1_HOST_PORT" \
    "$LOCAL_ADMIN_BIND_ADDRESS" "$ZK_2_HOST_PORT" \
    "$LOCAL_ADMIN_BIND_ADDRESS" "$ZK_3_HOST_PORT"
printf "\nNext commands:\n"
printf "  make health\n"
printf "  make readiness\n"
printf "  make topics\n"
