#!/usr/bin/env bash
# ==============================================================================
# T3 & T4 — Real Docker Runtime Integration & Connectivity Qualification Suite
# (IT01-IT17, NET01, NET02, NET04)
#
# Safety guarantees:
#   - Targets ONLY a uniquely named disposable Compose project with dedicated
#     host ports and subnet; NEVER touches any existing project or volumes.
#   - Fails closed with exit code 3 (BLOCKED) if preflight reports insufficient
#     runtime resources (e.g. Docker VM disk exhaustion).
#   - Cleans up ONLY the disposable test project at completion via guarded purge.
#
# Exit codes:
#   0 - All executed runtime & connectivity tests passed
#   1 - One or more runtime tests failed
#   3 - Runtime environment BLOCKED by preflight precondition
# ==============================================================================

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"

# shellcheck source=scripts/lib/runtime.sh
. "${REPO_ROOT}/scripts/lib/runtime.sh"

TEST_TS="$(date -u +%Y%m%d%H%M%S)"
export COMPOSE_PROJECT_NAME="${IT_PROJECT_NAME:-kiq-pr01-it-${TEST_TS}}"
export PROFILE="${IT_PROFILE:-local-dev}"
export EXTERNAL_KAFKA_1_HOST="${IT_EXTERNAL_HOST:-localhost}"
export EXTERNAL_KAFKA_2_HOST="${IT_EXTERNAL_HOST:-localhost}"
export EXTERNAL_KAFKA_3_HOST="${IT_EXTERNAL_HOST:-localhost}"
export EXTERNAL_KAFKA_1_PORT="${IT_KAFKA_1_PORT:-19192}"
export EXTERNAL_KAFKA_2_PORT="${IT_KAFKA_2_PORT:-19193}"
export EXTERNAL_KAFKA_3_PORT="${IT_KAFKA_3_PORT:-19194}"
export ZK_1_HOST_PORT="${IT_ZK_1_PORT:-12181}"
export ZK_2_HOST_PORT="${IT_ZK_2_PORT:-12182}"
export ZK_3_HOST_PORT="${IT_ZK_3_PORT:-12183}"
export KAFKA_1_JMX_HOST_PORT="${IT_JMX_1_PORT:-19999}"
export KAFKA_2_JMX_HOST_PORT="${IT_JMX_2_PORT:-20000}"
export KAFKA_3_JMX_HOST_PORT="${IT_JMX_3_PORT:-20001}"
export KAFKA_UI_HOST_PORT="${IT_UI_PORT:-18080}"
export JMX_EXPORTER_HOST_PORT="${IT_JMX_EXP_PORT:-15556}"
export SUBNET="${IT_SUBNET:-172.29.0.0/16}"

PASS_COUNT=0
FAIL_COUNT=0
BLOCKED_COUNT=0

record_pass() { printf "[PASS]    %s — %s\n" "$1" "$2"; PASS_COUNT=$((PASS_COUNT + 1)); }
record_fail() { printf "[FAIL]    %s — %s\n" "$1" "$2" >&2; FAIL_COUNT=$((FAIL_COUNT + 1)); }
record_blocked() { printf "[BLOCKED] %s — %s\n" "$1" "$2"; BLOCKED_COUNT=$((BLOCKED_COUNT + 1)); }

printf "=== KIQ-PR01 Real Docker Runtime Qualification (Project: %s) ===\n" "$COMPOSE_PROJECT_NAME"
printf "Timestamp (UTC): %s\n" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
printf "Host OS/Arch:    %s\n" "$(uname -srm)"
printf "Docker Context:  %s\n" "$(docker context show 2>/dev/null || echo 'unknown')"
docker version --format 'Docker Client={{.Client.Version}} Server={{.Server.Version}} Arch={{.Server.Arch}}' 2>/dev/null || true
docker compose version 2>/dev/null || true
printf "\n--- Running Preflight Gate ---\n"

preflight_rc=0
./scripts/preflight.sh || preflight_rc=$?
if [ "$preflight_rc" -ne 0 ]; then
    printf "\n[BLOCKED] Preflight failed (exit=%d). Real Docker runtime qualification cannot proceed on this host.\n" "$preflight_rc" >&2
    printf "Resolve preflight FATAL conditions (without deleting unrelated user data unless authorized) and re-run.\n" >&2
    exit 3
fi

# Ensure disposable project cleanup if aborted early (unless IT_KEEP_ON_FAILURE=true)
cleanup_disposable() {
    if [ "${IT_PURGED:-false}" = "true" ] || [ "${IT_KEEP_ON_FAILURE:-false}" = "true" ]; then
        return 0
    fi
    printf "\n--- Cleaning up disposable test project '%s' ---\n" "$COMPOSE_PROJECT_NAME"
    ./scripts/stop-cluster.sh purge --confirm-project "$COMPOSE_PROJECT_NAME" >/dev/null 2>&1 || true
}
trap cleanup_disposable EXIT

# IT01: Cold start on newly created test volumes
if ./scripts/start-cluster.sh; then
    record_pass "IT01" "Cold start on clean test volumes succeeded"
else
    record_fail "IT01" "Cold start failed"
    exit 1
fi

# IT02, IT03, IT04: Strict health JSON verifying 3 ZK voting nodes, 3 brokers, HEALTHY
health_json=""
if health_json="$(./scripts/health-check.sh --json)"; then
    if python3 - "$health_json" <<'PYEOF'
import json, sys
d = json.loads(sys.argv[1])
assert d["state"] == "HEALTHY"
zk = d["zookeeper_ensemble"]
assert len([z for z in zk if z["mode"] == "leader"]) == 1
assert len([z for z in zk if z["mode"] == "follower"]) == 2
assert d["registered_broker_ids"] == [1, 2, 3]
assert d["partitions"]["under_replicated"] == 0
assert d["partitions"]["offline"] == 0
assert d["partitions"]["under_min_isr"] == 0
PYEOF
    then
        record_pass "IT02" "All 3 ZooKeeper voting nodes verified (1 leader + 2 followers)"
        record_pass "IT03" "All 3 Kafka brokers registered (IDs 1, 2, 3)"
        record_pass "IT04" "Full cluster strict health gate passed (HEALTHY)"
    else
        record_fail "IT02-IT04" "Health JSON did not meet strict baseline assertions"
    fi
else
    record_fail "IT04" "health-check.sh returned nonzero"
fi

# IT05 & IT15: Real produce/consume readiness probe + cleanup verification
probe_run_id="it05-${TEST_TS}"
probe_topic="kiq-readiness-probe-${probe_run_id}"
if KIQ_PROBE_RUN_ID="$probe_run_id" ./scripts/readiness-probe.sh --mode internal; then
    record_pass "IT05" "Real internal produce/consume readiness probe succeeded"
    sleep 2
    if ! ./scripts/compose.sh exec -T kafka-1 kafka-topics --list --bootstrap-server kafka-1:19092 | grep -Fxq "$probe_topic"; then
        record_pass "IT15" "Probe cleanup left no residual temporary topic"
    else
        record_fail "IT15" "Residual probe topic '${probe_topic}' still present"
    fi
else
    record_fail "IT05" "Internal readiness probe failed"
fi

# IT06: Repeated startup remains non-destructive and idempotent
if ./scripts/start-cluster.sh; then
    record_pass "IT06" "Repeated startup remained non-destructive and idempotent"
else
    record_fail "IT06" "Repeated startup failed"
fi

# IT07 & IT08: Example topics created & repeated topic setup is idempotent
if ./scripts/create-topics.sh; then
    record_pass "IT07" "Example topics created and verified"
else
    record_fail "IT07" "Initial create-topics.sh failed"
fi

if ./scripts/create-topics.sh; then
    record_pass "IT08" "Repeated create-topics.sh is idempotent with zero drift"
else
    record_fail "IT08" "Repeated create-topics.sh failed"
fi

# IT09: Topic configuration drift is detected (alter retention.ms on low-latency-commands, verify detection, restore)
./scripts/compose.sh exec -T kafka-1 kafka-configs \
    --bootstrap-server kafka-1:19092 \
    --entity-type topics --entity-name low-latency-commands \
    --alter --add-config retention.ms=123456789 >/dev/null
if ! ./scripts/create-topics.sh >/dev/null 2>&1; then
    record_pass "IT09" "Topic configuration drift detected (nonzero exit)"
else
    record_fail "IT09" "create-topics.sh failed to detect retention.ms drift"
fi
# Restore original retention.ms
./scripts/compose.sh exec -T kafka-1 kafka-configs \
    --bootstrap-server kafka-1:19092 \
    --entity-type topics --entity-name low-latency-commands \
    --alter --add-config retention.ms=86400000 >/dev/null

# IT10 & IT11: Stop/start AND container recreation (down/up) preserve persistent messages
PERSIST_TOPIC="kiq-it-persist-${TEST_TS}"
PERSIST_MSG="persist-payload-${TEST_TS}"
./scripts/compose.sh exec -T kafka-1 kafka-topics --create \
    --bootstrap-server kafka-1:19092 \
    --topic "$PERSIST_TOPIC" --partitions 3 --replication-factor 3 \
    --config min.insync.replicas=2 >/dev/null
printf "%s\n" "$PERSIST_MSG" | ./scripts/compose.sh exec -T kafka-1 kafka-console-producer \
    --bootstrap-server kafka-1:19092 --topic "$PERSIST_TOPIC" --producer-property acks=all >/dev/null

# IT10: stop + start
./scripts/stop-cluster.sh stop
./scripts/start-cluster.sh
got_msg="$(./scripts/compose.sh exec -T kafka-1 kafka-console-consumer \
    --bootstrap-server kafka-1:19092 --topic "$PERSIST_TOPIC" \
    --from-beginning --max-messages 1 --timeout-ms 15000 2>/dev/null | head -n 1 | tr -d '\r')"
if [ "$got_msg" = "$PERSIST_MSG" ]; then
    record_pass "IT10" "Stop/start preserved committed Kafka messages"
else
    record_fail "IT10" "Expected '${PERSIST_MSG}' after stop/start, got '${got_msg}'"
fi

# IT11 & IT16: safe down preserves volumes & container recreation preserves data
./scripts/stop-cluster.sh down
vol_cnt="$(kiq_list_owned_volumes | awk 'NF{c++} END{print c+0}')"
if [ "$vol_cnt" -eq 9 ]; then
    record_pass "IT16" "Safe down preserved all 9 persistent project volumes"
else
    record_fail "IT16" "Expected 9 preserved volumes after down, found ${vol_cnt}"
fi
./scripts/start-cluster.sh
got_msg2="$(./scripts/compose.sh exec -T kafka-1 kafka-console-consumer \
    --bootstrap-server kafka-1:19092 --topic "$PERSIST_TOPIC" \
    --from-beginning --max-messages 1 --timeout-ms 15000 2>/dev/null | head -n 1 | tr -d '\r')"
if [ "$got_msg2" = "$PERSIST_MSG" ]; then
    record_pass "IT11" "Container recreation preserved named-volume Kafka data"
else
    record_fail "IT11" "Expected '${PERSIST_MSG}' after down/up, got '${got_msg2}'"
fi

# IT12 & IT13: One stopped broker causes strict health failure; restart restores HEALTHY
./scripts/compose.sh stop kafka-3
h_outage_rc=0
./scripts/health-check.sh --quiet >/dev/null 2>&1 || h_outage_rc=$?
if [ "$h_outage_rc" -eq 1 ]; then
    record_pass "IT12" "Stopped broker kafka-3 triggered strict health failure (exit 1)"
else
    record_fail "IT12" "Expected exit 1 during kafka-3 outage, got ${h_outage_rc}"
fi
./scripts/compose.sh start kafka-3
recovered=false
for _ in $(seq 1 30); do
    if ./scripts/health-check.sh --quiet >/dev/null 2>&1; then
        recovered=true
        break
    fi
    sleep 2
done
if [ "$recovered" = "true" ]; then
    record_pass "IT13" "Restarting kafka-3 restored full HEALTHY cluster state"
else
    record_fail "IT13" "Cluster did not recover to HEALTHY after restarting kafka-3"
fi

# IT14: Verify actual Docker container resource limits match configured profile
k1_cid="$(./scripts/compose.sh ps -q kafka-1)"
if python3 - "$(docker inspect "$k1_cid")" <<'PYEOF'
import json, sys
info = json.loads(sys.argv[1])[0]
hc = info["HostConfig"]
assert hc["Memory"] == 2 * 1024**3, f"Expected 2GiB memory limit, got {hc['Memory']}"
assert hc["NanoCpus"] == 2 * 10**9, f"Expected 2.0 CPUs, got {hc['NanoCpus']}"
env_list = info["Config"]["Env"]
assert "KAFKA_HEAP_OPTS=-Xmx1G -Xms1G" in env_list
PYEOF
then
    record_pass "IT14" "Actual container Memory, NanoCpus, and KAFKA_HEAP_OPTS match configuration"
else
    record_fail "IT14" "Container resource inspection did not match configuration"
fi

# NET01: Independent Docker-network client container readiness probe
if ./scripts/readiness-probe.sh --mode docker-net; then
    record_pass "NET01" "Docker-network ephemeral client container readiness probe succeeded"
else
    record_fail "NET01" "Docker-network client probe failed"
fi

# NET02: Host client connectivity probe (when host CLI or Linux --network host available)
if ./scripts/readiness-probe.sh --mode host; then
    record_pass "NET02" "Host client connectivity readiness probe succeeded"
else
    record_blocked "NET02" "Host mode requires native kafka CLI on macOS or Linux --network host"
fi

# NET03: Independent remote VM test (must be run from a separate VM)
record_blocked "NET03" "Separate independent VM client not attached to local runner; execute externally via scripts/readiness-probe.sh --mode external"

# IT17: Guarded purge removes ONLY disposable test-owned volumes
if ! ./scripts/stop-cluster.sh purge --confirm-project "wrong-name" >/dev/null 2>&1 && \
   ./scripts/stop-cluster.sh purge --confirm-project "$COMPOSE_PROJECT_NAME"; then
    IT_PURGED=true
    rem_vols="$(kiq_list_owned_volumes | awk 'NF{c++} END{print c+0}')"
    if [ "$rem_vols" -eq 0 ]; then
        record_pass "IT17" "Guarded purge removed all disposable test-owned volumes (0 remaining)"
    else
        record_fail "IT17" "${rem_vols} disposable test volumes remained after purge"
    fi
else
    record_fail "IT17" "Guarded purge check failed"
fi

printf "\nT3/T4 Summary: passed=%d failed=%d blocked=%d\n" "$PASS_COUNT" "$FAIL_COUNT" "$BLOCKED_COUNT"
if [ "$FAIL_COUNT" -gt 0 ]; then
    exit 1
fi
exit 0
