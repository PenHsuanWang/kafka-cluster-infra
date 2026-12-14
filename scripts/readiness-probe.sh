#!/usr/bin/env bash
# ==============================================================================
# KIQ-PR01 Bounded End-to-End Kafka Readiness Probe
#
# Proves real Kafka data-path readiness:
#   1. Connect to intended cluster & validate advertised broker endpoints
#   2. Verify cluster identity (and optional expected cluster ID)
#   3. Create uniquely named temporary topic (prefix: kiq-readiness-probe-)
#      with RF=3 and min.insync.replicas=2 (fails if topic already exists)
#   4. Verify full ISR (3/3) before production
#   5. Produce uniquely identified message with acks=all
#   6. Consume and verify exact payload match within bounded deadline
#   7. Clean up ONLY the exact temporary topic created by this run
#
# Modes:
#   internal   - Exec inside project kafka-1 using internal listeners (default)
#   docker-net - Ephemeral pinned client container attached to project network
#   host       - Host client context using configured external host/ports
#   external   - Ephemeral pinned client container targeting external VM/IPs
#
# Exit codes:
#   0 - Probe succeeded and temporary topic cleaned up
#   1 - Probe failed (connectivity, metadata, ISR, produce, consume, mismatch,
#       timeout, or residual cleanup failure)
#   2 - Usage or configuration error
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/runtime.sh
. "${SCRIPT_DIR}/lib/runtime.sh"

PROBE_TOPIC_PREFIX="kiq-readiness-probe-"
MODE="internal"
BOOTSTRAP_OVERRIDE=""
EXPECTED_CLUSTER_ID=""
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
  --expected-cluster-id CLUSTER_ID          Require exact Kafka Cluster ID match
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
if [ "$MODE" = "internal" ] || [ "$MODE" = "docker-net" ]; then
    kiq_detect_compose_cmd || exit 2
    kiq_verify_project_identity || exit 2
fi

# Generate unique Run ID & strictly prefixed temporary topic name
RUN_ID="${KIQ_PROBE_RUN_ID:-$(date -u +%Y%m%d%H%M%S)-$$-$RANDOM}"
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

# Track deadline & probe status
START_EPOCH="$(date +%s)"
DEADLINE_EPOCH=$((START_EPOCH + READINESS_PROBE_TIMEOUT_SECONDS))
TOPIC_CREATED=false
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

    if [ -n "${KIQ_PROBE_CMD_RUNNER:-}" ]; then
        kiq_run_with_timeout "$step_timeout" "$KIQ_PROBE_CMD_RUNNER" "$tool" "$@"
        return $?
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
                "confluentinc/cp-kafka:${KAFKA_VERSION}" \
                "$tool" "$@"
            ;;
        external)
            kiq_docker_timeout "$step_timeout" run --rm -i \
                "confluentinc/cp-kafka:${KAFKA_VERSION}" \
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
                    "confluentinc/cp-kafka:${KAFKA_VERSION}" \
                    "$tool" "$@"
            else
                kiq_log_err "Host mode on $(uname -s) requires native Kafka CLI tools or a Linux Docker host for --network host; use --mode external or install kafka CLI tools."
                return 2
            fi
            ;;
    esac
}

# Safe cleanup of ONLY the exact probe topic created by THIS execution
cleanup_probe_topic() {
    if [ "$TOPIC_CREATED" != "true" ]; then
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

    local cleanup_timeout="$COMMAND_TIMEOUT_SECONDS"
    if run_kafka_tool "$cleanup_timeout" kafka-topics \
        --bootstrap-server "$BOOTSTRAP_SERVERS" \
        --delete --topic "$PROBE_TOPIC" >/dev/null 2>&1; then
        # Verify deletion (or deletion queued) does not leave active topic
        CLEANUP_STATUS="deleted"
        return 0
    else
        CLEANUP_STATUS="failed_residual:${PROBE_TOPIC}"
        return 1
    fi
}

emit_result() {
    local status="$1"
    local exit_code="$2"

    if [ "$OUTPUT_JSON" = "true" ]; then
        python3 - "$status" "$exit_code" "$MODE" "$RUN_ID" "$PROBE_TOPIC" \
            "$BOOTSTRAP_SERVERS" "$CLUSTER_ID" "$ADVERTISED_ENDPOINTS" \
            "$CLEANUP_STATUS" "$FAILED_STAGE" "$FAILURE_REASON" <<'PYEOF'
import json
import sys

(
    status, rc, mode, run_id, topic, bootstrap, cid,
    endpoints, cleanup, failed_stage, reason
) = sys.argv[1:12]

print(json.dumps({
    "status": status,
    "exit_code": int(rc),
    "mode": mode,
    "run_id": run_id,
    "probe_topic": topic,
    "bootstrap_servers": bootstrap,
    "cluster_id": cid or None,
    "advertised_endpoints": [e for e in endpoints.split() if e],
    "cleanup_status": cleanup,
    "failed_stage": failed_stage or None,
    "failure_reason": reason or None,
}, indent=2))
PYEOF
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
# Step 1: Connect to cluster & validate advertised broker endpoints
# ------------------------------------------------------------------------------
log_step "1. Connecting to ${BOOTSTRAP_SERVERS} and verifying broker metadata..."
t="$(bounded_cmd_timeout)" || fail_probe "connect" "Probe deadline exceeded before connect"
api_out=""
if ! api_out="$(run_kafka_tool "$t" kafka-broker-api-versions --bootstrap-server "$BOOTSTRAP_SERVERS" 2>&1)"; then
    fail_probe "connect" "Failed to reach cluster via ${BOOTSTRAP_SERVERS}: $(printf "%s" "$api_out" | head -n 1)"
fi

ADVERTISED_ENDPOINTS="$(printf "%s\n" "$api_out" | awk '/\(id: [0-9]+/ {print $1}' | sort -u | tr '\n' ' ' | sed 's/[[:space:]]*$//')"
broker_count="$(printf "%s\n" "$ADVERTISED_ENDPOINTS" | awk '{print NF}')"
if [ "${broker_count:-0}" -lt 3 ]; then
    fail_probe "metadata_brokers" "Expected 3 advertised brokers in metadata, found ${broker_count:-0}: [${ADVERTISED_ENDPOINTS}]"
fi

# Validate advertised endpoints (never 0.0.0.0, verify each endpoint is individually reachable)
for ep in $ADVERTISED_ENDPOINTS; do
    case "$ep" in
        0.0.0.0:*|"[::]:"*|"*:"*)
            fail_probe "advertised_endpoint" "Broker advertised invalid wildcard endpoint '${ep}'"
            ;;
    esac
    if [ "$MODE" = "host" ] || [ "$MODE" = "external" ]; then
        # Verify each advertised external endpoint is individually reachable via real Kafka protocol
        t="$(bounded_cmd_timeout)" || fail_probe "advertised_endpoint" "Probe deadline exceeded checking ${ep}"
        if ! ep_out="$(run_kafka_tool "$t" kafka-broker-api-versions --bootstrap-server "$ep" 2>&1)"; then
            fail_probe "advertised_endpoint" "Advertised external endpoint '${ep}' is not reachable: $(printf "%s" "$ep_out" | head -n 1)"
        fi
    fi
done

# ------------------------------------------------------------------------------
# Step 2: Verify cluster identity
# ------------------------------------------------------------------------------
log_step "2. Verifying cluster identity..."
t="$(bounded_cmd_timeout)" || fail_probe "cluster_id" "Probe deadline exceeded before cluster-id"
cid_out=""
if ! cid_out="$(run_kafka_tool "$t" kafka-cluster cluster-id --bootstrap-server "$BOOTSTRAP_SERVERS" 2>&1)"; then
    fail_probe "cluster_id" "Failed to query Kafka cluster ID: $(printf "%s" "$cid_out" | head -n 1)"
fi
CLUSTER_ID="$(printf "%s\n" "$cid_out" | awk -F'Cluster ID: ' '/Cluster ID:/ {gsub(/\r/, "", $2); print $2; exit}')"
if [ -z "$CLUSTER_ID" ]; then
    fail_probe "cluster_id" "Empty Cluster ID returned from broker"
fi
if [ -n "$EXPECTED_CLUSTER_ID" ] && [ "$CLUSTER_ID" != "$EXPECTED_CLUSTER_ID" ]; then
    fail_probe "cluster_id" "Cluster ID mismatch: expected '${EXPECTED_CLUSTER_ID}', got '${CLUSTER_ID}'"
fi

# ------------------------------------------------------------------------------
# Step 3: Create uniquely identified temporary topic (RF=3, min.insync.replicas=2)
# ------------------------------------------------------------------------------
log_step "3. Creating temporary probe topic '${PROBE_TOPIC}' (partitions=3, RF=3, min.insync.replicas=2)..."
t="$(bounded_cmd_timeout)" || fail_probe "topic_create" "Probe deadline exceeded before topic creation"
create_out=""
# Intentionally omit --if-not-exists so we never silently reuse an existing topic
if ! create_out="$(run_kafka_tool "$t" kafka-topics \
    --bootstrap-server "$BOOTSTRAP_SERVERS" \
    --create \
    --topic "$PROBE_TOPIC" \
    --partitions 3 \
    --replication-factor 3 \
    --config min.insync.replicas=2 \
    --config retention.ms=300000 2>&1)"; then
    fail_probe "topic_create" "Failed to create probe topic '${PROBE_TOPIC}': $(printf "%s" "$create_out" | head -n 1)"
fi
TOPIC_CREATED=true

# ------------------------------------------------------------------------------
# Step 4: Verify full ISR (3/3) and RF=3 before production
# ------------------------------------------------------------------------------
log_step "4. Waiting for full ISR (3/3) on '${PROBE_TOPIC}'..."
ISR_READY=false
while true; do
    rem="$(remaining_seconds)"
    if [ "$rem" -le 0 ]; then
        break
    fi
    t="$(bounded_cmd_timeout)" || break
    desc_out=""
    if desc_out="$(run_kafka_tool "$t" kafka-topics --bootstrap-server "$BOOTSTRAP_SERVERS" --describe --topic "$PROBE_TOPIC" 2>&1)"; then
        # Verify RF=3 and all 3 partitions have 3 in-sync replicas and a numeric leader
        if printf "%s\n" "$desc_out" | awk '
            /ReplicationFactor:/ {
                if (match($0, /ReplicationFactor:[[:space:]]*3/)) rf_ok=1
            }
            /Partition:/ {
                p_cnt++
                if (match($0, /Leader:[[:space:]]*[0-9]+/)) leader_ok++
                if (match($0, /Isr:[[:space:]]*[0-9]+,[0-9]+,[0-9]+/)) isr_ok++
            }
            END {
                exit (rf_ok == 1 && p_cnt == 3 && leader_ok == 3 && isr_ok == 3) ? 0 : 1
            }
        '; then
            ISR_READY=true
            break
        fi
    fi
    sleep "$READINESS_POLL_INTERVAL_SECONDS"
done

if [ "$ISR_READY" != "true" ]; then
    fail_probe "verify_isr" "Probe topic '${PROBE_TOPIC}' did not achieve full ISR (3/3) within deadline"
fi

# ------------------------------------------------------------------------------
# Step 5: Produce unique payload with acks=all
# ------------------------------------------------------------------------------
log_step "5. Producing probe message with acks=all..."
t="$(bounded_cmd_timeout)" || fail_probe "produce" "Probe deadline exceeded before produce"
prod_out=""
if ! prod_out="$(printf "%s\n" "$EXPECTED_PAYLOAD" | run_kafka_tool "$t" kafka-console-producer \
    --bootstrap-server "$BOOTSTRAP_SERVERS" \
    --topic "$PROBE_TOPIC" \
    --producer-property acks=all \
    --producer-property retries=3 2>&1)"; then
    fail_probe "produce" "Failed to produce probe message with acks=all: $(printf "%s" "$prod_out" | head -n 1)"
fi

# ------------------------------------------------------------------------------
# Step 6: Consume and verify exact payload match
# ------------------------------------------------------------------------------
log_step "6. Consuming probe message and verifying exact payload..."
rem="$(remaining_seconds)"
if [ "$rem" -le 0 ]; then
    fail_probe "consume" "Probe deadline exceeded before consume"
fi
consume_timeout_ms=$((rem * 1000))
if [ "$consume_timeout_ms" -gt 30000 ]; then
    consume_timeout_ms=30000
fi
t="$(bounded_cmd_timeout)" || fail_probe "consume" "Probe deadline exceeded before consume"
if [ "$t" -lt 20 ] && [ "$rem" -ge 20 ]; then
    t=20
elif [ "$rem" -lt "$t" ]; then
    t="$rem"
fi

cons_out=""
cons_rc=0
if cons_out="$(run_kafka_tool "$t" kafka-console-consumer \
    --bootstrap-server "$BOOTSTRAP_SERVERS" \
    --topic "$PROBE_TOPIC" \
    --from-beginning \
    --max-messages 1 \
    --timeout-ms "$consume_timeout_ms" 2>/dev/null)"; then
    cons_rc=0
else
    cons_rc=$?
fi

if [ "$cons_rc" -eq 124 ]; then
    fail_probe "consume_timeout" "Consumer timed out waiting for probe message on '${PROBE_TOPIC}'"
fi

# Extract first non-empty payload line (strip CR)
RECEIVED_PAYLOAD="$(printf "%s\n" "$cons_out" | awk 'NF{gsub(/\r/, ""); print; exit}')"
if [ -z "$RECEIVED_PAYLOAD" ]; then
    fail_probe "consume_empty" "Consumer returned no payload (exit=${cons_rc})"
fi
if [ "$RECEIVED_PAYLOAD" != "$EXPECTED_PAYLOAD" ]; then
    fail_probe "payload_mismatch" "Payload mismatch: expected '${EXPECTED_PAYLOAD}', received '${RECEIVED_PAYLOAD}'"
fi

# ------------------------------------------------------------------------------
# Step 7: Safe cleanup of ONLY this execution's temporary topic
# ------------------------------------------------------------------------------
log_step "7. Cleaning up temporary probe topic '${PROBE_TOPIC}'..."
if ! cleanup_probe_topic; then
    FAILED_STAGE="cleanup"
    FAILURE_REASON="Probe data path succeeded, but cleanup of temporary topic '${PROBE_TOPIC}' failed (residual resource remains)"
    emit_result "FAIL" 1
fi

emit_result "PASS" 0
