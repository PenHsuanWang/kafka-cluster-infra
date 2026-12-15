#!/usr/bin/env bash
# ==============================================================================
# KIQ-PR01 Idempotent Topic Setup & Configuration Drift Verification
#
# Preserves all 5 baseline example topics and durability semantics:
#   - high-throughput-events   (12 partitions, RF=3, min.isr=2, lz4, 7d retention)
#   - medium-throughput-events (6 partitions,  RF=3, min.isr=2, lz4, 7d retention)
#   - low-latency-commands     (3 partitions,  RF=3, min.isr=2, lz4, 1d retention)
#   - audit-logs               (12 partitions, RF=3, min.isr=2, lz4, 30d retention)
#   - user-state-changelog     (6 partitions,  RF=3, min.isr=2, lz4, compact)
#
# Behavior:
#   1. Checks whether each topic already exists (fail-closed on query error)
#   2. Creates missing topics with exact required settings
#   3. Verifies actual partition count, replication factor, and effective topic
#      configuration for EVERY topic (existing or newly created)
#   4. Fails with explicit drift diagnostics if an existing topic differs from
#      its required specification; NEVER deletes/recreates or alters existing data
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/runtime.sh
. "${SCRIPT_DIR}/lib/runtime.sh"
# shellcheck source=scripts/lib/security.sh
. "${SCRIPT_DIR}/lib/security.sh"

BOOTSTRAP_SERVERS="kafka-1:19092,kafka-2:19093,kafka-3:19094"
VERIFY_ONLY=false

for arg in "$@"; do
    case "$arg" in
        --verify-only) VERIFY_ONLY=true ;;
        -h|--help)
            cat <<'EOF'
Usage: scripts/create-topics.sh [--verify-only]

Creates missing example topics and verifies partition count, replication factor,
and topic configurations for all 5 baseline topics. Fails on configuration drift.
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

if [ -z "${KIQ_TOPICS_CMD_RUNNER:-}" ]; then
    kiq_detect_compose_cmd
    kiq_verify_project_identity
fi

SECURE_CMD_CONFIG_ARGS=()
if [ "${KAFKA_SECURITY_MODE:-plaintext}" = "sasl_ssl" ]; then
    if [ -z "${KIQ_TOPICS_CMD_RUNNER:-}" ]; then
        topics_did="$(kiq_get_docker_daemon_id)"
        KIQ_ENV_SECRETS_DIR="$(kiq_sec_env_secrets_dir "$topics_did" "$COMPOSE_PROJECT_NAME")"
        export KIQ_ENV_SECRETS_DIR
        if ! kiq_sec_validate_environment_security "$KIQ_ENV_SECRETS_DIR" "$topics_did" "$COMPOSE_PROJECT_NAME"; then
            kiq_log_err "Refusing to run topic management in sasl_ssl mode without verified security material (no PLAINTEXT downgrade)"
            exit 1
        fi
    fi
    SECURE_CMD_CONFIG_ARGS=(--command-config /etc/kafka/secrets/broker-admin.properties)
fi

run_kafka_tool() {
    local tool="$1"
    shift
    if [ "${#SECURE_CMD_CONFIG_ARGS[@]}" -gt 0 ]; then
        set -- "$@" ${SECURE_CMD_CONFIG_ARGS[@]+"${SECURE_CMD_CONFIG_ARGS[@]}"}
    fi
    if [ -n "${KIQ_TOPICS_CMD_RUNNER:-}" ]; then
        kiq_run_with_timeout "$COMMAND_TIMEOUT_SECONDS" "$KIQ_TOPICS_CMD_RUNNER" "$tool" "$@"
    else
        kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" exec -T kafka-1 "$tool" "$@"
    fi
}

kiq_log_info "=== KIQ-PR01 Topic Management & Drift Verification (project: ${COMPOSE_PROJECT_NAME}) ==="

# Fetch current topic list (fail-closed: never convert query failure into empty list)
EXISTING_TOPICS=""
if ! EXISTING_TOPICS="$(run_kafka_tool kafka-topics --list --bootstrap-server "$BOOTSTRAP_SERVERS" 2>&1)"; then
    kiq_log_err "Failed to list topics from ${BOOTSTRAP_SERVERS}: $(printf "%s" "$EXISTING_TOPICS" | head -n 1)"
    exit 1
fi

topic_exists() {
    local name="$1"
    printf "%s\n" "$EXISTING_TOPICS" | awk -v t="$name" '$0 == t {found=1; exit} END {exit found ? 0 : 1}'
}

DRIFT_ERRORS=0
CREATE_ERRORS=0

# Ensure topic exists (unless --verify-only) and verify exact partitions, RF, and config pairs
# Usage: ensure_and_verify_topic <name> <partitions> <rf> <key=val> [<key=val> ...]
ensure_and_verify_topic() {
    local topic="$1"
    local req_parts="$2"
    local req_rf="$3"
    shift 3

    local config_args=()
    local kv
    for kv in "$@"; do
        config_args+=(--config "$kv")
    done

    if topic_exists "$topic"; then
        printf "  Topic '%s' already exists; verifying configuration...\n" "$topic"
    elif [ "$VERIFY_ONLY" = "true" ]; then
        kiq_log_err "Topic '${topic}' is missing (--verify-only mode)"
        DRIFT_ERRORS=$((DRIFT_ERRORS + 1))
        return 0
    else
        printf "  Creating topic '%s' (partitions=%s, rf=%s)...\n" "$topic" "$req_parts" "$req_rf"
        local create_out=""
        if ! create_out="$(run_kafka_tool kafka-topics \
            --create \
            --bootstrap-server "$BOOTSTRAP_SERVERS" \
            --topic "$topic" \
            --partitions "$req_parts" \
            --replication-factor "$req_rf" \
            "${config_args[@]}" 2>&1)"; then
            kiq_log_err "Failed to create topic '${topic}': $(printf "%s" "$create_out" | head -n 1)"
            CREATE_ERRORS=$((CREATE_ERRORS + 1))
            return 0
        fi
    fi

    # Describe topic metadata (actual PartitionCount and ReplicationFactor)
    local desc_out=""
    if ! desc_out="$(run_kafka_tool kafka-topics --describe --bootstrap-server "$BOOTSTRAP_SERVERS" --topic "$topic" 2>&1)"; then
        kiq_log_err "Failed to describe topic '${topic}': $(printf "%s" "$desc_out" | head -n 1)"
        DRIFT_ERRORS=$((DRIFT_ERRORS + 1))
        return 0
    fi

    local actual_parts actual_rf
    actual_parts="$(printf "%s\n" "$desc_out" | awk 'match($0, /PartitionCount:[[:space:]]*([0-9]+)/) { s=substr($0, RSTART, RLENGTH); sub(/PartitionCount:[[:space:]]*/, "", s); print s; exit }')"
    actual_rf="$(printf "%s\n" "$desc_out" | awk 'match($0, /ReplicationFactor:[[:space:]]*([0-9]+)/) { s=substr($0, RSTART, RLENGTH); sub(/ReplicationFactor:[[:space:]]*/, "", s); print s; exit }')"

    local topic_drift=0
    if [ "$actual_parts" != "$req_parts" ]; then
        kiq_log_err "DRIFT [${topic}]: PartitionCount expected=${req_parts}, actual=${actual_parts:-unknown}"
        topic_drift=1
    fi
    if [ "$actual_rf" != "$req_rf" ]; then
        kiq_log_err "DRIFT [${topic}]: ReplicationFactor expected=${req_rf}, actual=${actual_rf:-unknown}"
        topic_drift=1
    fi

    # Query effective topic configs via kafka-configs (--all returns effective defaults + overrides)
    local cfg_out=""
    if ! cfg_out="$(run_kafka_tool kafka-configs \
        --bootstrap-server "$BOOTSTRAP_SERVERS" \
        --entity-type topics \
        --entity-name "$topic" \
        --describe --all 2>&1)"; then
        kiq_log_err "Failed to describe configs for topic '${topic}': $(printf "%s" "$cfg_out" | head -n 1)"
        DRIFT_ERRORS=$((DRIFT_ERRORS + 1))
        return 0
    fi

    # Verify every required key=value against effective configs
    for kv in "$@"; do
        local exp_k="${kv%%=*}"
        local exp_v="${kv#*=}"
        local act_v=""
        # Format from kafka-configs --describe --all:
        #   min.insync.replicas=2 sensitive=false synonyms={...}
        act_v="$(printf "%s\n" "$cfg_out" | awk -v key="$exp_k" '
            {
                gsub(/^[[:space:]]+/, "")
                if (index($0, key "=") == 1) {
                    rest = substr($0, length(key) + 2)
                    sub(/[[:space:]].*$/, "", rest)
                    print rest
                    exit
                }
            }
        ')"
        if [ "$act_v" != "$exp_v" ]; then
            kiq_log_err "DRIFT [${topic}]: config '${exp_k}' expected='${exp_v}', actual='${act_v:-unset}'"
            topic_drift=1
        fi
    done

    if [ "$topic_drift" -ne 0 ]; then
        DRIFT_ERRORS=$((DRIFT_ERRORS + 1))
    else
        kiq_log_ok "Topic '${topic}' verified (partitions=${actual_parts}, rf=${actual_rf})"
    fi
}

# Baseline Topic Definitions (preserving existing topology & durability semantics)
ensure_and_verify_topic "high-throughput-events" 12 3 \
    "min.insync.replicas=2" \
    "compression.type=lz4" \
    "retention.ms=604800000" \
    "segment.ms=600000" \
    "max.message.bytes=1048576"

ensure_and_verify_topic "medium-throughput-events" 6 3 \
    "min.insync.replicas=2" \
    "compression.type=lz4" \
    "retention.ms=604800000" \
    "segment.ms=600000" \
    "max.message.bytes=1048576"

ensure_and_verify_topic "low-latency-commands" 3 3 \
    "min.insync.replicas=2" \
    "compression.type=lz4" \
    "retention.ms=86400000" \
    "segment.ms=600000" \
    "max.message.bytes=1048576"

ensure_and_verify_topic "audit-logs" 12 3 \
    "min.insync.replicas=2" \
    "compression.type=lz4" \
    "retention.ms=2592000000" \
    "segment.ms=600000" \
    "max.message.bytes=1048576"

ensure_and_verify_topic "user-state-changelog" 6 3 \
    "min.insync.replicas=2" \
    "cleanup.policy=compact" \
    "compression.type=lz4" \
    "segment.ms=600000" \
    "min.cleanable.dirty.ratio=0.5"

if [ "$CREATE_ERRORS" -gt 0 ] || [ "$DRIFT_ERRORS" -gt 0 ]; then
    kiq_log_err "Topic verification failed (create_errors=${CREATE_ERRORS}, drift_errors=${DRIFT_ERRORS}). Existing topics were NOT modified or deleted."
    exit 1
fi

kiq_log_ok "All 5 baseline topics verified with zero configuration drift"
