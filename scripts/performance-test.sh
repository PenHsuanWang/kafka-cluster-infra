#!/usr/bin/env bash
# ==============================================================================
# KIQ-PR01 Hardened Quick Performance Test Script (R09)
#
# Preserves the existing producer/consumer perf test workflow while guaranteeing:
#   - Project-scoped Compose execution (no hardcoded `docker exec kafka-1`)
#   - Fail-closed topic listing & creation (never suppresses errors or mistakes
#     a topic-list error for topic absence)
#   - Full verification of topic partitions=12, RF=3, min.insync.replicas=2,
#     and compression.type=lz4
#   - Explicit topic ownership tracking: optional --cleanup ONLY deletes the
#     topic if it was created by THIS execution (never deletes pre-existing topics)
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/runtime.sh
. "${SCRIPT_DIR}/lib/runtime.sh"
# shellcheck source=scripts/lib/security.sh
. "${SCRIPT_DIR}/lib/security.sh"

BOOTSTRAP_SERVERS="kafka-1:19092,kafka-2:19093,kafka-3:19094"
TEST_TOPIC="${PERF_TEST_TOPIC:-performance-test-topic}"
NUM_RECORDS="${PERF_NUM_RECORDS:-10000}"
RECORD_SIZE="${PERF_RECORD_SIZE:-102400}"
THROUGHPUT="${PERF_THROUGHPUT:-1000}"
CLEANUP_AFTER=false

for arg in "$@"; do
    case "$arg" in
        --cleanup) CLEANUP_AFTER=true ;;
        -h|--help)
            cat <<'EOF'
Usage: scripts/performance-test.sh [--cleanup]

Options:
  --cleanup  Delete the performance-test topic ONLY if created by this execution
             (pre-existing topics are never deleted)

Environment overrides:
  PERF_TEST_TOPIC=performance-test-topic
  PERF_NUM_RECORDS=10000
  PERF_RECORD_SIZE=102400
  PERF_THROUGHPUT=1000
EOF
            exit 0
            ;;
        *)
            kiq_log_err "Unknown argument: ${arg}"
            exit 2
            ;;
    esac
done

kiq_load_runtime_config
kiq_validate_config

if [ -z "${KIQ_PERF_CMD_RUNNER:-}" ]; then
    kiq_detect_compose_cmd
    kiq_verify_project_identity
fi

if [ "${KAFKA_SECURITY_MODE:-plaintext}" = "sasl_ssl" ] && [ -z "${KIQ_PERF_CMD_RUNNER:-}" ]; then
    perf_did="$(kiq_get_docker_daemon_id)"
    KIQ_ENV_SECRETS_DIR="$(kiq_sec_env_secrets_dir "$perf_did" "$COMPOSE_PROJECT_NAME")"
    export KIQ_ENV_SECRETS_DIR
    if ! kiq_sec_validate_environment_security "$KIQ_ENV_SECRETS_DIR" "$perf_did" "$COMPOSE_PROJECT_NAME"; then
        kiq_log_err "Refusing to run performance test in sasl_ssl mode without verified security material (no PLAINTEXT downgrade)"
        exit 1
    fi
fi

run_kafka_tool() {
    local timeout_sec="$1"
    shift
    local tool="$1"
    shift
    if [ "${KAFKA_SECURITY_MODE:-plaintext}" = "sasl_ssl" ]; then
        case "$tool" in
            kafka-topics|kafka-configs)
                set -- "$@" --command-config /etc/kafka/secrets/broker-admin.properties
                ;;
            kafka-producer-perf-test)
                set -- "$@" --producer.config /etc/kafka/secrets/broker-admin.properties
                ;;
            kafka-consumer-perf-test)
                set -- "$@" --consumer.config /etc/kafka/secrets/broker-admin.properties
                ;;
        esac
    fi
    if [ -n "${KIQ_PERF_CMD_RUNNER:-}" ]; then
        kiq_run_with_timeout "$timeout_sec" "$KIQ_PERF_CMD_RUNNER" "$tool" "$@"
    else
        kiq_compose_timeout "$timeout_sec" exec -T kafka-1 "$tool" "$@"
    fi
}

kiq_log_info "=== Kafka Performance Test (project: ${COMPOSE_PROJECT_NAME}) ==="

# 1. Fail-closed topic existence check (never mistake list error for absent topic)
existing_topics=""
if ! existing_topics="$(run_kafka_tool "$COMMAND_TIMEOUT_SECONDS" kafka-topics --list --bootstrap-server "$BOOTSTRAP_SERVERS" 2>&1)"; then
    kiq_log_err "Failed to query Kafka topics on ${BOOTSTRAP_SERVERS}: $(printf "%s" "$existing_topics" | head -n 1)"
    exit 1
fi
if printf "%s\n" "$existing_topics" | grep -Eq '\b(ERROR|Exception|Error while executing|Timed out waiting)\b'; then
    kiq_log_err "Kafka topic listing returned error output: $(printf "%s" "$existing_topics" | head -n 1)"
    exit 1
fi

TOPIC_CREATED_BY_THIS_RUN=false
if ! printf "%s\n" "$existing_topics" | awk -v t="$TEST_TOPIC" '$0 == t {found=1; exit} END {exit found ? 0 : 1}'; then
    kiq_log_info "Creating test topic '${TEST_TOPIC}' (partitions=12, rf=3, min.insync.replicas=2, compression.type=lz4)..."
    run_kafka_tool "$COMMAND_TIMEOUT_SECONDS" kafka-topics --create \
        --bootstrap-server "$BOOTSTRAP_SERVERS" \
        --topic "$TEST_TOPIC" \
        --partitions 12 \
        --replication-factor 3 \
        --config min.insync.replicas=2 \
        --config compression.type=lz4
    TOPIC_CREATED_BY_THIS_RUN=true
else
    kiq_log_info "Using pre-existing topic '${TEST_TOPIC}' (will NOT be deleted even if --cleanup is passed)"
fi

# 2. Verify test topic metadata AND required durability/compression configs (R09)
desc_out=""
if ! desc_out="$(run_kafka_tool "$COMMAND_TIMEOUT_SECONDS" kafka-topics --describe --bootstrap-server "$BOOTSTRAP_SERVERS" --topic "$TEST_TOPIC" 2>&1)"; then
    kiq_log_err "Failed to describe test topic '${TEST_TOPIC}': $(printf "%s" "$desc_out" | head -n 1)"
    exit 1
fi
act_parts="$(printf "%s\n" "$desc_out" | awk 'match($0, /PartitionCount:[[:space:]]*([0-9]+)/) { s=substr($0, RSTART, RLENGTH); sub(/PartitionCount:[[:space:]]*/, "", s); print s; exit }')"
act_rf="$(printf "%s\n" "$desc_out" | awk 'match($0, /ReplicationFactor:[[:space:]]*([0-9]+)/) { s=substr($0, RSTART, RLENGTH); sub(/ReplicationFactor:[[:space:]]*/, "", s); print s; exit }')"

if [ "$act_parts" != "12" ] || [ "$act_rf" != "3" ]; then
    kiq_log_err "Test topic '${TEST_TOPIC}' topology mismatch: expected partitions=12 rf=3, got partitions=${act_parts:-unknown} rf=${act_rf:-unknown}"
    exit 1
fi

cfg_out=""
if ! cfg_out="$(run_kafka_tool "$COMMAND_TIMEOUT_SECONDS" kafka-configs \
    --bootstrap-server "$BOOTSTRAP_SERVERS" \
    --entity-type topics \
    --entity-name "$TEST_TOPIC" \
    --describe --all 2>&1)"; then
    kiq_log_err "Failed to describe configs for test topic '${TEST_TOPIC}': $(printf "%s" "$cfg_out" | head -n 1)"
    exit 1
fi

extract_topic_cfg() {
    local key="$1"
    printf "%s\n" "$cfg_out" | awk -v k="$key" '
        {
            gsub(/^[[:space:]]+/, "")
            if (index($0, k "=") == 1) {
                rest = substr($0, length(k) + 2)
                sub(/[[:space:]].*$/, "", rest)
                print rest
                exit
            }
        }
    '
}

act_min_isr="$(extract_topic_cfg "min.insync.replicas")"
act_comp="$(extract_topic_cfg "compression.type")"
if [ "$act_min_isr" != "2" ] || [ "$act_comp" != "lz4" ]; then
    kiq_log_err "Test topic '${TEST_TOPIC}' config mismatch: expected min.insync.replicas=2 compression.type=lz4, got min.insync.replicas=${act_min_isr:-unset} compression.type=${act_comp:-unset}"
    exit 1
fi
kiq_log_ok "Test topic '${TEST_TOPIC}' verified (partitions=12, rf=3, min.insync.replicas=2, compression.type=lz4)"

# 3. Producer Performance Test (bounded; Kafka 4.x uses --command-property per KIP-1147)
PERF_STEP_TIMEOUT="${PERF_STEP_TIMEOUT_SECONDS:-300}"
printf "\n%b=== Producer Performance Test ===%b\n" "$KIQ_YELLOW" "$KIQ_NC"
printf "Target: %s msgs/sec @ %s bytes (runtime=%s)\n\n" "$THROUGHPUT" "$RECORD_SIZE" "$KAFKA_RUNTIME"

if [ "$KAFKA_RUNTIME" = "kraft" ]; then
    run_kafka_tool "$PERF_STEP_TIMEOUT" kafka-producer-perf-test \
        --topic "$TEST_TOPIC" \
        --num-records "$NUM_RECORDS" \
        --record-size "$RECORD_SIZE" \
        --throughput "$THROUGHPUT" \
        --command-property "bootstrap.servers=${BOOTSTRAP_SERVERS}" \
        --command-property acks=all \
        --command-property compression.type=lz4 \
        --command-property linger.ms=100 \
        --command-property batch.size=1048576 \
        --command-property buffer.memory=67108864
else
    run_kafka_tool "$PERF_STEP_TIMEOUT" kafka-producer-perf-test \
        --topic "$TEST_TOPIC" \
        --num-records "$NUM_RECORDS" \
        --record-size "$RECORD_SIZE" \
        --throughput "$THROUGHPUT" \
        --producer-props \
            "bootstrap.servers=${BOOTSTRAP_SERVERS}" \
            acks=all \
            compression.type=lz4 \
            linger.ms=100 \
            batch.size=1048576 \
            buffer.memory=67108864
fi

# 4. Consumer Performance Test (bounded; --threads removed in Kafka 4.x)
printf "\n%b=== Consumer Performance Test ===%b\n\n" "$KIQ_YELLOW" "$KIQ_NC"

if [ "$KAFKA_RUNTIME" = "kraft" ]; then
    run_kafka_tool "$PERF_STEP_TIMEOUT" kafka-consumer-perf-test \
        --topic "$TEST_TOPIC" \
        --bootstrap-server "$BOOTSTRAP_SERVERS" \
        --messages "$NUM_RECORDS" \
        --group "perf-test-consumer-group-$$" \
        --show-detailed-stats
else
    run_kafka_tool "$PERF_STEP_TIMEOUT" kafka-consumer-perf-test \
        --topic "$TEST_TOPIC" \
        --bootstrap-server "$BOOTSTRAP_SERVERS" \
        --messages "$NUM_RECORDS" \
        --threads 12 \
        --group "perf-test-consumer-group-$$" \
        --show-detailed-stats
fi

printf "\n%b=== Performance Test Complete ===%b\n" "$KIQ_GREEN" "$KIQ_NC"
printf "Note: Results depend on allocated profile/hardware and are not standalone PR01 qualification evidence.\n"

# 5. Scoped cleanup: ONLY delete if created by THIS run (never delete pre-existing topics) (R09)
if [ "$CLEANUP_AFTER" = "true" ]; then
    if [ "$TOPIC_CREATED_BY_THIS_RUN" = "true" ]; then
        kiq_log_info "Cleaning up test topic '${TEST_TOPIC}' (created by this run)..."
        run_kafka_tool "$COMMAND_TIMEOUT_SECONDS" kafka-topics --delete \
            --bootstrap-server "$BOOTSTRAP_SERVERS" \
            --topic "$TEST_TOPIC"
        kiq_log_ok "Test topic '${TEST_TOPIC}' deleted"
    else
        kiq_log_warn "Refusing to delete pre-existing topic '${TEST_TOPIC}' (not created by this execution)"
    fi
fi
