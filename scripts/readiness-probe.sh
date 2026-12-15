#!/usr/bin/env bash
# ==============================================================================
# KIQ-PR01 Bounded End-to-End Kafka Readiness Probe (Hardened — R05)
#
# Proves real Kafka data-path readiness:
#   1. Require / independently establish expected Cluster ID BEFORE any mutation
#      (--expected-cluster-id is mandatory for --mode external)
#   2. Connect to intended cluster, verify exact broker IDs {1,2,3}, validate
#      advertised endpoints (reject 0.0.0.0; verify external endpoints individually)
#   3. Verify target Cluster ID matches expected Cluster ID BEFORE creating topic
#   4. Create uniquely named temporary topic (prefix: kiq-readiness-probe-)
#      with partitions=3, RF=3, min.insync.replicas=2 (never --if-not-exists)
#   5. Verify topic identity, partition count, RF=3, min.insync.replicas=2,
#      and full ISR (distinct broker IDs {1,2,3} on every partition)
#   6. Produce unique payload synchronously with acks=all and verify delivery
#   7. Consume with strict exit-code==0 contract and verify exact payload match
#   8. Delete ONLY this run's exact temporary topic AND verify via kafka-topics
#      --list that the topic is actually absent (fail on residual or list error)
#
# Exit codes:
#   0 - Probe succeeded and temporary topic verified deleted
#   1 - Probe failed (identity, metadata, ISR, produce, consume, mismatch,
#       timeout, or cleanup verification/residual failure)
#   2 - Usage or configuration error (including missing external cluster ID)
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/runtime.sh
. "${SCRIPT_DIR}/lib/runtime.sh"
# shellcheck source=scripts/lib/security.sh
. "${SCRIPT_DIR}/lib/security.sh"

PROBE_TOPIC_PREFIX="kiq-readiness-probe-"
MODE="internal"
BOOTSTRAP_OVERRIDE=""
EXPECTED_CLUSTER_ID=""
CLIENT_CONFIG_FILE=""
OUTPUT_JSON=false
KEEP_TOPIC_ON_FAILURE=false

while [ "$#" -gt 0 ]; do
    case "$1" in
        --mode)
            [ "$#" -ge 2 ] || { kiq_log_err "--mode requires a value"; exit 2; }
            MODE="$2"
            shift 2
            ;;
        --bootstrap-servers)
            [ "$#" -ge 2 ] || { kiq_log_err "--bootstrap-servers requires a value"; exit 2; }
            BOOTSTRAP_OVERRIDE="$2"
            shift 2
            ;;
        --expected-cluster-id)
            [ "$#" -ge 2 ] || { kiq_log_err "--expected-cluster-id requires a value"; exit 2; }
            EXPECTED_CLUSTER_ID="$2"
            shift 2
            ;;
        --command-config)
            [ "$#" -ge 2 ] || { kiq_log_err "--command-config requires a client properties path"; exit 2; }
            CLIENT_CONFIG_FILE="$2"
            shift 2
            ;;
        --json)
            OUTPUT_JSON=true
            shift
            ;;
        --keep-topic-on-failure)
            KEEP_TOPIC_ON_FAILURE=true
            shift
            ;;
        -h|--help)
            cat <<'EOF'
Usage: scripts/readiness-probe.sh [options]

Options:
  --mode internal|docker-net|host|external  Client execution context (default: internal)
  --bootstrap-servers HOST:PORT,...         Override bootstrap server list
  --expected-cluster-id CLUSTER_ID          Expected Kafka Cluster ID (REQUIRED for external mode)
  --json                                    Emit machine-readable JSON result
EOF
            exit 0
            ;;
        *)
            kiq_log_err "Unknown argument: $1"
            exit 2
            ;;
    esac
done

case "$MODE" in
    internal|docker-net|host|external) ;;
    *)
        kiq_log_err "Invalid mode '${MODE}' (expected: internal, docker-net, host, external)"
        exit 2
        ;;
esac

# Load & validate runtime config
kiq_load_runtime_config || exit 2
kiq_validate_config || exit 2

# External target qualification REQUIRES explicit expected Cluster ID (R05)
if [ "$MODE" = "external" ] && [ -z "$EXPECTED_CLUSTER_ID" ]; then
    kiq_log_err "External readiness probe requires explicit --expected-cluster-id before mutating target cluster"
    exit 2
fi

if [ "$MODE" = "internal" ] || [ "$MODE" = "docker-net" ] || [ "$MODE" = "host" ]; then
    if [ -z "${KIQ_PROBE_CMD_RUNNER:-}" ]; then
        kiq_detect_compose_cmd || exit 2
        kiq_verify_project_identity || exit 2
    fi
fi

# Secure client configuration validation (WP03.8, EU26):
# NEVER silently downgrade to anonymous PLAINTEXT when KAFKA_SECURITY_MODE=sasl_ssl!
PROBE_CONTAINER_CONFIG=""
PROBE_CLIENT_MOUNT_DIR=""
if [ "${KAFKA_SECURITY_MODE:-plaintext}" = "sasl_ssl" ]; then
    if [ "$MODE" = "internal" ]; then
        if [ -z "${KIQ_PROBE_CMD_RUNNER:-}" ]; then
            probe_did="$(kiq_get_docker_daemon_id)" || { kiq_log_err "Secure readiness probe aborted (no PLAINTEXT downgrade): cannot query Docker daemon identity"; exit 1; }
            KIQ_ENV_SECRETS_DIR="$(kiq_sec_env_secrets_dir "$probe_did" "$COMPOSE_PROJECT_NAME")"
            export KIQ_ENV_SECRETS_DIR
            if ! kiq_sec_validate_environment_security "$KIQ_ENV_SECRETS_DIR" "$probe_did" "$COMPOSE_PROJECT_NAME"; then
                kiq_log_err "Secure readiness probe aborted (no PLAINTEXT downgrade): missing or invalid environment security material"
                exit 1
            fi
        fi
        PROBE_CONTAINER_CONFIG="/etc/kafka/secrets/readiness-client.properties"
    else
        if [ -z "$CLIENT_CONFIG_FILE" ] && [ -z "${KIQ_PROBE_CMD_RUNNER:-}" ]; then
            if [ "$MODE" = "docker-net" ] || [ "$MODE" = "host" ]; then
                probe_did="$(kiq_get_docker_daemon_id 2>/dev/null || true)"
                if [ -n "$probe_did" ]; then
                    def_sec="$(kiq_sec_env_secrets_dir "$probe_did" "$COMPOSE_PROJECT_NAME")"
                    if [ "$MODE" = "docker-net" ] && [ -f "${def_sec}/clients/kiq-readiness.container.properties" ]; then
                        CLIENT_CONFIG_FILE="${def_sec}/clients/kiq-readiness.container.properties"
                    elif [ "$MODE" = "host" ] && [ -f "${def_sec}/clients/kiq-readiness.properties" ]; then
                        CLIENT_CONFIG_FILE="${def_sec}/clients/kiq-readiness.properties"
                    fi
                fi
            fi
        fi
        if [ -z "$CLIENT_CONFIG_FILE" ] || [ ! -f "$CLIENT_CONFIG_FILE" ] || [ ! -r "$CLIENT_CONFIG_FILE" ]; then
            kiq_log_err "Secure readiness probe (KAFKA_SECURITY_MODE=sasl_ssl, mode=${MODE}) requires a valid --command-config client properties file (refusing PLAINTEXT downgrade)"
            exit 2
        fi
        kiq_sec_assert_permissions "$CLIENT_CONFIG_FILE" "file" || exit 2
        PROBE_CLIENT_MOUNT_DIR="$(cd "$(dirname "$CLIENT_CONFIG_FILE")" && pwd -P)"
        PROBE_CONTAINER_CONFIG="/kiq-client-secrets/$(basename "$CLIENT_CONFIG_FILE")"
    fi
fi

# Generate collision-resistant unique Run ID & strictly prefixed temporary topic name (R11)
_kiq_probe_rand="$(python3 -c 'import secrets; print(secrets.token_hex(4))' 2>/dev/null || printf "%04x%04x" "$RANDOM" "$RANDOM")"
RUN_ID="${KIQ_PROBE_RUN_ID:-$(date -u +%Y%m%d%H%M%S)-$$-${_kiq_probe_rand}}"
PROBE_TOPIC="${PROBE_TOPIC_PREFIX}${RUN_ID}"
EXPECTED_PAYLOAD="kiq-pr01-probe:${RUN_ID}:ok"

# Validate topic name strictly matches reserved prefix (safety guard for cleanup)
is_valid_probe_topic() {
    local t="$1"
    case "$t" in
        "${PROBE_TOPIC_PREFIX}"*) ;;
        *) return 1 ;;
    esac
    if [[ "$t" =~ [^A-Za-z0-9._-] ]]; then
        return 1
    fi
    return 0
}

if ! is_valid_probe_topic "$PROBE_TOPIC"; then
    kiq_log_err "Refusing invalid probe topic name: '${PROBE_TOPIC}'"
    exit 2
fi

# Resolve bootstrap servers for selected mode
if [ -n "$BOOTSTRAP_OVERRIDE" ]; then
    BOOTSTRAP_SERVERS="$BOOTSTRAP_OVERRIDE"
else
    case "$MODE" in
        internal|docker-net)
            BOOTSTRAP_SERVERS="kafka-1:19092,kafka-2:19093,kafka-3:19094"
            ;;
        host|external)
            BOOTSTRAP_SERVERS="${EXTERNAL_KAFKA_1_HOST}:${EXTERNAL_KAFKA_1_PORT},${EXTERNAL_KAFKA_2_HOST}:${EXTERNAL_KAFKA_2_PORT},${EXTERNAL_KAFKA_3_HOST}:${EXTERNAL_KAFKA_3_PORT}"
            ;;
    esac
fi

# Track deadline & probe status (R11: separate acknowledged ownership from uncertain creation)
START_EPOCH="$(date +%s)"
DEADLINE_EPOCH=$((START_EPOCH + READINESS_PROBE_TIMEOUT_SECONDS))
TOPIC_OWNED_ACKNOWLEDGED=false
TOPIC_CREATE_UNCERTAIN=false
CLEANUP_STATUS="not_needed"
CLUSTER_ID=""
FAILED_STAGE=""
FAILURE_REASON=""
ADVERTISED_ENDPOINTS=""

remaining_seconds() {
    local now
    now="$(date +%s)"
    local rem=$((DEADLINE_EPOCH - now))
    if [ "$rem" -le 0 ]; then
        printf "0\n"
    else
        printf "%d\n" "$rem"
    fi
}

bounded_cmd_timeout() {
    local rem
    rem="$(remaining_seconds)"
    if [ "$rem" -le 0 ]; then
        return 124
    fi
    if [ "$rem" -lt "$COMMAND_TIMEOUT_SECONDS" ]; then
        printf "%d\n" "$rem"
    else
        printf "%d\n" "$COMMAND_TIMEOUT_SECONDS"
    fi
}

# Execute a Kafka CLI tool in the appropriate client context
# Supports KIQ_PROBE_CMD_RUNNER override for deterministic unit testing
run_kafka_tool() {
    local step_timeout="$1"
    shift
    local tool="$1"
    shift

    local cfg_path=""
    if [ "${KAFKA_SECURITY_MODE:-plaintext}" = "sasl_ssl" ]; then
        if [ "$MODE" = "host" ] && [ -n "$CLIENT_CONFIG_FILE" ]; then
            cfg_path="$CLIENT_CONFIG_FILE"
        else
            cfg_path="$PROBE_CONTAINER_CONFIG"
        fi
        case "$tool" in
            kafka-broker-api-versions|kafka-cluster|kafka-topics|kafka-consumer-groups)
                set -- "$@" --command-config "$cfg_path"
                ;;
            kafka-console-producer)
                set -- "$@" --producer.config "$cfg_path"
                ;;
            kafka-console-consumer)
                set -- "$@" --consumer.config "$cfg_path"
                ;;
        esac
    fi

    if [ -n "${KIQ_PROBE_CMD_RUNNER:-}" ]; then
        kiq_run_with_timeout "$step_timeout" "$KIQ_PROBE_CMD_RUNNER" "$tool" "$@"
        return $?
    fi

    local -a sec_mount=()
    if [ -n "$PROBE_CLIENT_MOUNT_DIR" ]; then
        sec_mount=(-v "${PROBE_CLIENT_MOUNT_DIR}:/kiq-client-secrets:ro")
    fi

    case "$MODE" in
        internal)
            kiq_compose_timeout "$step_timeout" exec -T kafka-1 "$tool" "$@"
            ;;
        docker-net)
            local net_name
            net_name="$(kiq_project_network_name)"
            kiq_docker_timeout "$step_timeout" run --rm -i \
                --network "$net_name" \
                ${sec_mount[@]+"${sec_mount[@]}"} \
                "confluentinc/cp-kafka:${KIQ_EFFECTIVE_KAFKA_VERSION}" \
                "$tool" "$@"
            ;;
        external)
            kiq_docker_timeout "$step_timeout" run --rm -i \
                ${sec_mount[@]+"${sec_mount[@]}"} \
                "confluentinc/cp-kafka:${KIQ_EFFECTIVE_KAFKA_VERSION}" \
                "$tool" "$@"
            ;;
        host)
            if command -v "$tool" >/dev/null 2>&1; then
                kiq_run_with_timeout "$step_timeout" "$tool" "$@"
            elif command -v "${tool}.sh" >/dev/null 2>&1; then
                kiq_run_with_timeout "$step_timeout" "${tool}.sh" "$@"
            elif [ "$(uname -s)" = "Linux" ]; then
                kiq_docker_timeout "$step_timeout" run --rm -i \
                    --network host \
                    ${sec_mount[@]+"${sec_mount[@]}"} \
                    "confluentinc/cp-kafka:${KIQ_EFFECTIVE_KAFKA_VERSION}" \
                    "$tool" "$@"
            else
                kiq_log_err "Host mode on $(uname -s) requires native Kafka CLI tools or a Linux Docker host for --network host"
                return 2
            fi
            ;;
    esac
}

# Independently establish expected Cluster ID from local project kafka-1 when not supplied (R05)
establish_expected_cluster_id() {
    if [ -n "$EXPECTED_CLUSTER_ID" ]; then
        return 0
    fi

    local t
    t="$(bounded_cmd_timeout)" || return 124
    local cid_out=""
    if [ -n "${KIQ_PROBE_CMD_RUNNER:-}" ]; then
        cid_out="$(kiq_run_with_timeout "$t" "$KIQ_PROBE_CMD_RUNNER" kafka-cluster cluster-id --bootstrap-server "kafka-1:19092" 2>&1)" || return 1
    elif [ "${KAFKA_SECURITY_MODE:-plaintext}" = "sasl_ssl" ]; then
        cid_out="$(kiq_compose_timeout "$t" exec -T kafka-1 kafka-cluster cluster-id --bootstrap-server "kafka-1:19092" --command-config /etc/kafka/secrets/broker-admin.properties 2>&1)" || return 1
    else
        cid_out="$(kiq_compose_timeout "$t" exec -T kafka-1 kafka-cluster cluster-id --bootstrap-server "localhost:19092" 2>&1)" || return 1
    fi

    local parsed
    parsed="$(printf "%s\n" "$cid_out" | awk -F'Cluster ID: ' '/^Cluster ID:/ {gsub(/\r/, "", $2); print $2; exit}')"
    if [ -z "$parsed" ]; then
        return 1
    fi
    EXPECTED_CLUSTER_ID="$parsed"
    return 0
}

# Safe cleanup of ONLY an acknowledged probe-owned temporary topic + verified absence (R05, R11)
# NEVER automatically deletes a topic whose creation was not acknowledged by the broker.
cleanup_probe_topic() {
    if [ "$TOPIC_OWNED_ACKNOWLEDGED" != "true" ]; then
        if [ "$TOPIC_CREATE_UNCERTAIN" = "true" ]; then
            # Read-only inspection to report outcome accurately without deleting unverified ownership
            local obs_list=""
            if ! obs_list="$(run_kafka_tool "$COMMAND_TIMEOUT_SECONDS" kafka-topics --bootstrap-server "$BOOTSTRAP_SERVERS" --list 2>&1)"; then
                CLEANUP_STATUS="uncertain_outcome_list_failed:${PROBE_TOPIC}"
            elif printf "%s\n" "$obs_list" | awk -v t="$PROBE_TOPIC" '$0 == t {found=1; exit} END {exit found ? 0 : 1}'; then
                CLEANUP_STATUS="uncertain_ownership_retained_for_manual_inspection:${PROBE_TOPIC}"
            else
                CLEANUP_STATUS="confirmed_not_created"
            fi
            return 0
        fi
        CLEANUP_STATUS="not_needed"
        return 0
    fi
    if [ "$KEEP_TOPIC_ON_FAILURE" = "true" ] && [ -n "$FAILED_STAGE" ]; then
        CLEANUP_STATUS="retained_on_failure"
        return 0
    fi
    if ! is_valid_probe_topic "$PROBE_TOPIC"; then
        CLEANUP_STATUS="refused_invalid_name"
        return 1
    fi

    local cleanup_allowance="${KIQ_PROBE_CLEANUP_TIMEOUT_SECONDS:-15}"
    local cleanup_deadline=$(($(date +%s) + cleanup_allowance))

    # Issue deletion strictly for exact acknowledged PROBE_TOPIC
    local del_out=""
    if ! del_out="$(run_kafka_tool "$COMMAND_TIMEOUT_SECONDS" kafka-topics \
        --bootstrap-server "$BOOTSTRAP_SERVERS" \
        --delete --topic "$PROBE_TOPIC" 2>&1)"; then
        CLEANUP_STATUS="delete_failed_residual:${PROBE_TOPIC}"
        return 1
    fi

    # Verify deletion actually completed via authoritative kafka-topics --list (bounded allowance)
    while true; do
        local list_out=""
        local rem=$((cleanup_deadline - $(date +%s)))
        local step_t="$COMMAND_TIMEOUT_SECONDS"
        if [ "$rem" -gt 0 ] && [ "$rem" -lt "$step_t" ]; then
            step_t="$rem"
        elif [ "$rem" -le 0 ]; then
            step_t=5
        fi

        if ! list_out="$(run_kafka_tool "$step_t" kafka-topics --bootstrap-server "$BOOTSTRAP_SERVERS" --list 2>&1)"; then
            CLEANUP_STATUS="cleanup_verify_list_failed:${PROBE_TOPIC}"
            return 1
        fi
        if printf "%s\n" "$list_out" | grep -Eq '\b(ERROR|Exception|Error while executing|Timed out waiting)\b'; then
            CLEANUP_STATUS="cleanup_verify_list_error:${PROBE_TOPIC}"
            return 1
        fi

        if ! printf "%s\n" "$list_out" | awk -v t="$PROBE_TOPIC" '$0 == t {found=1; exit} END {exit found ? 0 : 1}'; then
            CLEANUP_STATUS="verified_deleted"
            return 0
        fi

        if [ "$(date +%s)" -ge "$cleanup_deadline" ]; then
            CLEANUP_STATUS="residual_topic_persists:${PROBE_TOPIC}"
            return 1
        fi
        sleep 1
    done
}

emit_result() {
    local status="$1"
    local exit_code="$2"

    if [ "$OUTPUT_JSON" = "true" ]; then
        python3 -c '
import json, sys
(
    status, rc, mode, run_id, topic, bootstrap, exp_cid, cid,
    endpoints, cleanup, failed_stage, reason
) = sys.argv[1:13]

print(json.dumps({
    "status": status,
    "exit_code": int(rc),
    "mode": mode,
    "run_id": run_id,
    "probe_topic": topic,
    "bootstrap_servers": bootstrap,
    "expected_cluster_id": exp_cid or None,
    "cluster_id": cid or None,
    "advertised_endpoints": [e for e in endpoints.split() if e],
    "cleanup_status": cleanup,
    "failed_stage": failed_stage or None,
    "failure_reason": reason or None,
}, indent=2))
' "$status" "$exit_code" "$MODE" "$RUN_ID" "$PROBE_TOPIC" \
  "$BOOTSTRAP_SERVERS" "$EXPECTED_CLUSTER_ID" "$CLUSTER_ID" "$ADVERTISED_ENDPOINTS" \
  "$CLEANUP_STATUS" "$FAILED_STAGE" "$FAILURE_REASON"
    else
        if [ "$status" = "PASS" ]; then
            kiq_log_ok "Readiness probe PASSED (mode=${MODE}, cluster=${CLUSTER_ID}, topic=${PROBE_TOPIC}, cleanup=${CLEANUP_STATUS})"
        else
            kiq_log_err "Readiness probe FAILED at stage '${FAILED_STAGE}': ${FAILURE_REASON} (cleanup=${CLEANUP_STATUS})"
        fi
    fi
    exit "$exit_code"
}

fail_probe() {
    FAILED_STAGE="$1"
    FAILURE_REASON="$2"
    cleanup_probe_topic || true
    emit_result "FAIL" 1
}

log_step() {
    if [ "$OUTPUT_JSON" = "false" ]; then
        printf "  -> %s\n" "$*"
    fi
}

if [ "$OUTPUT_JSON" = "false" ]; then
    kiq_log_info "=== KIQ-PR01 End-to-End Readiness Probe (mode=${MODE}, run_id=${RUN_ID}) ==="
fi

# ------------------------------------------------------------------------------
# Step 0: Independently establish expected Cluster ID before any mutation (R05)
# ------------------------------------------------------------------------------
log_step "0. Establishing expected Cluster ID..."
if ! establish_expected_cluster_id; then
    fail_probe "expected_cluster_id" "Unable to independently establish expected Cluster ID before mutating cluster"
fi

# ------------------------------------------------------------------------------
# Step 1: Connect to cluster & strictly validate broker metadata & endpoints
# ------------------------------------------------------------------------------
log_step "1. Connecting to ${BOOTSTRAP_SERVERS} and verifying broker metadata..."
t="$(bounded_cmd_timeout)" || fail_probe "connect" "Probe deadline exceeded before connect"
api_out=""
api_rc=0
api_out="$(run_kafka_tool "$t" kafka-broker-api-versions --bootstrap-server "$BOOTSTRAP_SERVERS" 2>&1)" || api_rc=$?
if [ "$api_rc" -ne 0 ]; then
    fail_probe "connect" "Failed to reach cluster via ${BOOTSTRAP_SERVERS} (rc=${api_rc}): $(printf "%s" "$api_out" | head -n 1)"
fi

# Parse broker metadata strictly via Python (must have valid id:1,2,3 and no error/malformed lines)
parsed_meta=""
if ! parsed_meta="$(python3 -c '
import re, sys
text = sys.argv[1]
brokers = {}
for line in text.splitlines():
    m = re.match(r"^\s*([^\s]+:[0-9]+)\s+\(id:\s*([0-9]+)\s+rack:\s*([^)]*)\)\s*->\s*\(", line)
    if m:
        ep, bid = m.group(1), int(m.group(2))
        if bid in brokers and brokers[bid] != ep:
            print(f"conflicting endpoints for broker {bid}: {brokers[bid]} vs {ep}", file=sys.stderr)
            sys.exit(1)
        brokers[bid] = ep
if sorted(brokers.keys()) != [1, 2, 3]:
    print(f"expected broker IDs [1, 2, 3], found {sorted(brokers.keys())}", file=sys.stderr)
    sys.exit(1)
print(" ".join(brokers[i] for i in (1, 2, 3)))
' "$api_out" 2>&1)"; then
    fail_probe "metadata_brokers" "Invalid broker metadata from ${BOOTSTRAP_SERVERS}: ${parsed_meta}"
fi
ADVERTISED_ENDPOINTS="$parsed_meta"

# Validate advertised endpoints (never 0.0.0.0; verify each endpoint individually in host/external mode)
for ep in $ADVERTISED_ENDPOINTS; do
    case "$ep" in
        0.0.0.0:*|"[::]:"*|"*:"*)
            fail_probe "advertised_endpoint" "Broker advertised invalid wildcard endpoint '${ep}'"
            ;;
    esac
    if [ "$MODE" = "host" ] || [ "$MODE" = "external" ]; then
        t="$(bounded_cmd_timeout)" || fail_probe "advertised_endpoint" "Probe deadline exceeded checking ${ep}"
        ep_out=""
        if ! ep_out="$(run_kafka_tool "$t" kafka-broker-api-versions --bootstrap-server "$ep" 2>&1)"; then
            fail_probe "advertised_endpoint" "Advertised external endpoint '${ep}' is not reachable: $(printf "%s" "$ep_out" | head -n 1)"
        fi
    fi
done

# ------------------------------------------------------------------------------
# Step 2: Verify target Cluster ID matches expected Cluster ID BEFORE mutation
# ------------------------------------------------------------------------------
log_step "2. Verifying target Cluster ID matches '${EXPECTED_CLUSTER_ID}'..."
t="$(bounded_cmd_timeout)" || fail_probe "cluster_id" "Probe deadline exceeded before cluster-id"
cid_out=""
if ! cid_out="$(run_kafka_tool "$t" kafka-cluster cluster-id --bootstrap-server "$BOOTSTRAP_SERVERS" 2>&1)"; then
    fail_probe "cluster_id" "Failed to query Kafka cluster ID: $(printf "%s" "$cid_out" | head -n 1)"
fi
CLUSTER_ID="$(printf "%s\n" "$cid_out" | awk -F'Cluster ID: ' '/^Cluster ID:/ {gsub(/\r/, "", $2); print $2; exit}')"
if [ -z "$CLUSTER_ID" ]; then
    fail_probe "cluster_id" "Empty or malformed Cluster ID returned from broker"
fi
if [ "$CLUSTER_ID" != "$EXPECTED_CLUSTER_ID" ]; then
    fail_probe "cluster_id" "Cluster ID mismatch: expected '${EXPECTED_CLUSTER_ID}', got '${CLUSTER_ID}'"
fi

# ------------------------------------------------------------------------------
# Step 2.5: Verify proposed probe topic does NOT already exist before creation (R11)
# ------------------------------------------------------------------------------
log_step "2.5. Checking that proposed topic '${PROBE_TOPIC}' does not already exist..."
t="$(bounded_cmd_timeout)" || fail_probe "pre_create_list" "Probe deadline exceeded before pre-create topic check"
pre_topics_out=""
if ! pre_topics_out="$(run_kafka_tool "$t" kafka-topics --bootstrap-server "$BOOTSTRAP_SERVERS" --list 2>&1)"; then
    fail_probe "pre_create_list" "Failed to list existing topics before probe topic creation: $(printf "%s" "$pre_topics_out" | head -n 1)"
fi
if printf "%s\n" "$pre_topics_out" | grep -Eq '\b(ERROR|Exception|Error while executing|Timed out waiting)\b'; then
    fail_probe "pre_create_list" "Pre-create topic listing returned error output: $(printf "%s" "$pre_topics_out" | head -n 1)"
fi
if printf "%s\n" "$pre_topics_out" | awk -v t="$PROBE_TOPIC" '$0 == t {found=1; exit} END {exit found ? 0 : 1}'; then
    fail_probe "topic_collision" "Proposed probe topic '${PROBE_TOPIC}' already exists; refusing to adopt or mutate pre-existing topic"
fi

# ------------------------------------------------------------------------------
# Step 3: Create uniquely identified temporary topic (RF=3, min.insync.replicas=2)
# ------------------------------------------------------------------------------
log_step "3. Creating temporary probe topic '${PROBE_TOPIC}' (partitions=3, RF=3, min.insync.replicas=2)..."
t="$(bounded_cmd_timeout)" || fail_probe "topic_create" "Probe deadline exceeded before topic creation"
create_out=""
create_rc=0
create_out="$(run_kafka_tool "$t" kafka-topics \
    --bootstrap-server "$BOOTSTRAP_SERVERS" \
    --create \
    --topic "$PROBE_TOPIC" \
    --partitions 3 \
    --replication-factor 3 \
    --config min.insync.replicas=2 \
    --config retention.ms=300000 2>&1)" || create_rc=$?

if [ "$create_rc" -eq 124 ]; then
    # Creation outcome is uncertain: NEVER automatically delete unacknowledged topic (R11)
    TOPIC_CREATE_UNCERTAIN=true
    fail_probe "topic_create_timeout" "Timed out creating probe topic '${PROBE_TOPIC}' (ownership unacknowledged; will not auto-delete)"
elif [ "$create_rc" -ne 0 ]; then
    fail_probe "topic_create" "Failed to create probe topic '${PROBE_TOPIC}' (rc=${create_rc}): $(printf "%s" "$create_out" | head -n 1)"
fi
TOPIC_OWNED_ACKNOWLEDGED=true

# ------------------------------------------------------------------------------
# Step 4: Verify topic ownership, partitions=3, RF=3, min.isr=2, full ISR {1,2,3}
# ------------------------------------------------------------------------------
log_step "4. Verifying topic configuration and full ISR (3/3) on '${PROBE_TOPIC}'..."
ISR_READY=false
LAST_ISR_ERR=""
while true; do
    rem="$(remaining_seconds)"
    if [ "$rem" -le 0 ]; then
        break
    fi
    t="$(bounded_cmd_timeout)" || break
    desc_out=""
    if desc_out="$(run_kafka_tool "$t" kafka-topics --bootstrap-server "$BOOTSTRAP_SERVERS" --describe --topic "$PROBE_TOPIC" 2>&1)"; then
        if verify_err="$(python3 -c '
import re, sys
topic = sys.argv[1]
text = sys.argv[2]
lines = [l.strip() for l in text.splitlines() if l.strip()]
header_ok = False
min_isr_ok = False
parts = {}
for l in lines:
    if "PartitionCount:" in l and "ReplicationFactor:" in l:
        tm = re.search(r"Topic:\s*([^\s]+)", l)
        pm = re.search(r"PartitionCount:\s*([0-9]+)", l)
        rm = re.search(r"ReplicationFactor:\s*([0-9]+)", l)
        if tm and tm.group(1) == topic and pm and int(pm.group(1)) == 3 and rm and int(rm.group(1)) == 3:
            header_ok = True
        if re.search(r"min\.insync\.replicas=2(\b|,|$)", l):
            min_isr_ok = True
    elif "Partition:" in l:
        tm = re.search(r"Topic:\s*([^\s]+)", l)
        pm = re.search(r"Partition:\s*([0-9]+)", l)
        lm = re.search(r"Leader:\s*([0-9]+)", l)
        rm = re.search(r"Replicas:\s*([0-9,]+)", l)
        im = re.search(r"Isr:\s*([0-9,]+)", l)
        if not (tm and tm.group(1) == topic and pm and lm and rm and im):
            print(f"malformed partition line: {l}")
            sys.exit(1)
        pid = int(pm.group(1))
        leader = int(lm.group(1))
        replicas = sorted(set(int(x) for x in rm.group(1).split(",")))
        isr = sorted(set(int(x) for x in im.group(1).split(",")))
        if leader not in (1, 2, 3) or replicas != [1, 2, 3] or isr != [1, 2, 3]:
            print(f"partition {pid} not full ISR (leader={leader}, replicas={replicas}, isr={isr})")
            sys.exit(1)
        parts[pid] = True
if not header_ok:
    print("topic header missing exact topic/PartitionCount=3/ReplicationFactor=3")
    sys.exit(1)
if not min_isr_ok:
    print("topic header missing min.insync.replicas=2")
    sys.exit(1)
if sorted(parts.keys()) != [0, 1, 2]:
    print(f"expected partitions [0, 1, 2], got {sorted(parts.keys())}")
    sys.exit(1)
' "$PROBE_TOPIC" "$desc_out" 2>&1)"; then
            ISR_READY=true
            break
        else
            LAST_ISR_ERR="$verify_err"
        fi
    else
        LAST_ISR_ERR="describe failed: $(printf "%s" "$desc_out" | head -n 1)"
    fi

    rem="$(remaining_seconds)"
    if [ "$rem" -le 0 ]; then
        break
    fi
    sleep_for="$READINESS_POLL_INTERVAL_SECONDS"
    if [ "$rem" -lt "$sleep_for" ]; then
        sleep_for="$rem"
    fi
    sleep "$sleep_for"
done

if [ "$ISR_READY" != "true" ]; then
    fail_probe "verify_isr" "Probe topic '${PROBE_TOPIC}' failed ISR/config verification: ${LAST_ISR_ERR:-timeout}"
fi

# ------------------------------------------------------------------------------
# Step 5: Produce unique payload synchronously with acks=all
# ------------------------------------------------------------------------------
log_step "5. Producing probe message synchronously with acks=all..."
t="$(bounded_cmd_timeout)" || fail_probe "produce" "Probe deadline exceeded before produce"
prod_out=""
prod_rc=0
prod_out="$(printf "%s\n" "$EXPECTED_PAYLOAD" | run_kafka_tool "$t" kafka-console-producer \
    --bootstrap-server "$BOOTSTRAP_SERVERS" \
    --topic "$PROBE_TOPIC" \
    --sync \
    --producer-property acks=all \
    --producer-property retries=3 \
    --producer-property request.timeout.ms=10000 \
    --producer-property delivery.timeout.ms=15000 2>&1)" || prod_rc=$?

if [ "$prod_rc" -eq 124 ]; then
    fail_probe "produce_timeout" "Producer timed out delivering probe message"
elif [ "$prod_rc" -ne 0 ]; then
    fail_probe "produce" "Producer failed (rc=${prod_rc}): $(printf "%s" "$prod_out" | head -n 1)"
elif printf "%s\n" "$prod_out" | grep -Eq 'ERROR|Exception|NotEnoughReplicas|TimeoutException'; then
    fail_probe "produce" "Producer reported delivery error: $(printf "%s" "$prod_out" | grep -Em1 'ERROR|Exception|NotEnoughReplicas|TimeoutException')"
fi

# ------------------------------------------------------------------------------
# Step 6: Consume with strict exit-code==0 contract and verify exact payload
# ------------------------------------------------------------------------------
log_step "6. Consuming probe message and verifying exact payload..."
rem="$(remaining_seconds)"
if [ "$rem" -le 0 ]; then
    fail_probe "consume_timeout" "Probe deadline exceeded before consume"
fi
consume_timeout_ms=$((rem * 1000))
if [ "$consume_timeout_ms" -gt 30000 ]; then
    consume_timeout_ms=30000
fi
t="$(bounded_cmd_timeout)" || fail_probe "consume_timeout" "Probe deadline exceeded before consume"
if [ "$t" -lt 20 ] && [ "$rem" -ge 20 ]; then
    t=20
elif [ "$rem" -lt "$t" ]; then
    t="$rem"
fi

cons_out=""
cons_rc=0
cons_out="$(run_kafka_tool "$t" kafka-console-consumer \
    --bootstrap-server "$BOOTSTRAP_SERVERS" \
    --topic "$PROBE_TOPIC" \
    --from-beginning \
    --max-messages 1 \
    --timeout-ms "$consume_timeout_ms" 2>/dev/null)" || cons_rc=$?

if [ "$cons_rc" -eq 124 ]; then
    fail_probe "consume_timeout" "Consumer timed out waiting for probe message on '${PROBE_TOPIC}'"
elif [ "$cons_rc" -ne 0 ]; then
    fail_probe "consume_error" "Consumer exited nonzero (rc=${cons_rc}); refusing to accept partial output"
fi

# Extract first non-empty payload line (strip CR)
RECEIVED_PAYLOAD="$(printf "%s\n" "$cons_out" | awk 'NF{gsub(/\r/, ""); print; exit}')"
if [ -z "$RECEIVED_PAYLOAD" ]; then
    fail_probe "consume_empty" "Consumer exited 0 but returned no payload"
fi
if [ "$RECEIVED_PAYLOAD" != "$EXPECTED_PAYLOAD" ]; then
    fail_probe "payload_mismatch" "Payload mismatch: expected '${EXPECTED_PAYLOAD}', received '${RECEIVED_PAYLOAD}'"
fi

# ------------------------------------------------------------------------------
# Step 7: Safe cleanup + verified deletion of ONLY this execution's topic
# ------------------------------------------------------------------------------
log_step "7. Cleaning up and verifying deletion of temporary probe topic '${PROBE_TOPIC}'..."
if ! cleanup_probe_topic; then
    FAILED_STAGE="cleanup"
    FAILURE_REASON="Probe data path succeeded, but cleanup verification failed for '${PROBE_TOPIC}' (${CLEANUP_STATUS})"
    emit_result "FAIL" 1
fi

emit_result "PASS" 0
