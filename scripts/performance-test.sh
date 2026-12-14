#!/usr/bin/env bash
# ==============================================================================
# KIQ-PR01 Hardened Quick Performance Test Script
#
# Preserves the existing producer/consumer perf test workflow while correcting:
#   - Project-scoped Compose execution (no hardcoded `docker exec kafka-1`)
#   - Fail-closed topic setup and config verification (removes `|| true`)
#   - Non-interactive execution by default (use --cleanup to remove test topic)
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/runtime.sh
. "${SCRIPT_DIR}/lib/runtime.sh"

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
kiq_detect_compose_cmd
kiq_verify_project_identity

kiq_log_info "=== Kafka Performance Test (project: ${COMPOSE_PROJECT_NAME}) ==="

# Fail-closed topic existence check and creation (no `|| true` error suppression)
existing_topics=""
if ! existing_topics="$(kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T kafka-1 \
    kafka-topics --list --bootstrap-server "$BOOTSTRAP_SERVERS" 2>&1)"; then
    kiq_log_err "Failed to query Kafka topics on ${BOOTSTRAP_SERVERS}: $(printf "%s" "$existing_topics" | head -n 1)"
    exit 1
fi

if ! printf "%s\n" "$existing_topics" | awk -v t="$TEST_TOPIC" '$0 == t {found=1; exit} END {exit found ? 0 : 1}'; then
    kiq_log_info "Creating test topic '${TEST_TOPIC}' (partitions=12, rf=3, min.insync.replicas=2)..."
    kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T kafka-1 \
        kafka-topics --create \
            --bootstrap-server "$BOOTSTRAP_SERVERS" \
            --topic "$TEST_TOPIC" \
            --partitions 12 \
            --replication-factor 3 \
            --config min.insync.replicas=2 \
            --config compression.type=lz4
fi

# Verify test topic exists with expected RF=3 and partitions=12
desc_out="$(kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T kafka-1 \
    kafka-topics --describe --bootstrap-server "$BOOTSTRAP_SERVERS" --topic "$TEST_TOPIC")"
act_parts="$(printf "%s\n" "$desc_out" | awk 'match($0, /PartitionCount:[[:space:]]*([0-9]+)/) { s=substr($0, RSTART, RLENGTH); sub(/PartitionCount:[[:space:]]*/, "", s); print s; exit }')"
act_rf="$(printf "%s\n" "$desc_out" | awk 'match($0, /ReplicationFactor:[[:space:]]*([0-9]+)/) { s=substr($0, RSTART, RLENGTH); sub(/ReplicationFactor:[[:space:]]*/, "", s); print s; exit }')"

if [ "$act_parts" != "12" ] || [ "$act_rf" != "3" ]; then
    kiq_log_err "Test topic '${TEST_TOPIC}' configuration mismatch: expected partitions=12 rf=3, got partitions=${act_parts:-unknown} rf=${act_rf:-unknown}"
    exit 1
fi
kiq_log_ok "Test topic '${TEST_TOPIC}' verified (partitions=12, rf=3)"

# Producer Performance Test
printf "\n%b=== Producer Performance Test ===%b\n" "$KIQ_YELLOW" "$KIQ_NC"
printf "Target: %s msgs/sec @ %s bytes\n\n" "$THROUGHPUT" "$RECORD_SIZE"

kiq_compose exec -T kafka-1 kafka-producer-perf-test \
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

# Consumer Performance Test
printf "\n%b=== Consumer Performance Test ===%b\n\n" "$KIQ_YELLOW" "$KIQ_NC"

kiq_compose exec -T kafka-1 kafka-consumer-perf-test \
    --topic "$TEST_TOPIC" \
    --bootstrap-server "$BOOTSTRAP_SERVERS" \
    --messages "$NUM_RECORDS" \
    --threads 12 \
    --group "perf-test-consumer-group-$$" \
    --show-detailed-stats

printf "\n%b=== Performance Test Complete ===%b\n" "$KIQ_GREEN" "$KIQ_NC"
printf "Note: Results depend on allocated profile/hardware and are not standalone PR01 qualification evidence.\n"

if [ "$CLEANUP_AFTER" = "true" ]; then
    kiq_log_info "Cleaning up test topic '${TEST_TOPIC}'..."
    kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T kafka-1 \
        kafka-topics --delete \
            --bootstrap-server "$BOOTSTRAP_SERVERS" \
            --topic "$TEST_TOPIC"
    kiq_log_ok "Test topic '${TEST_TOPIC}' deleted"
fi
