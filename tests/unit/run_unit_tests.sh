#!/usr/bin/env bash
# ==============================================================================
# T1 — Automated Unit Regression Test Suite (UT01-UT24) for KIQ-PR01
#
# Uses isolated temporary directories and mocked Docker/Kafka CLI shims.
# Mocked unit test results verify script logic and fail-closed contracts;
# they are NOT reported as real Kafka runtime qualification evidence.
# ==============================================================================

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TMP_BASE="$(mktemp -d "${TMPDIR:-/tmp}/kiq-pr01-unit.XXXXXX")"
trap 'rm -rf "$TMP_BASE"' EXIT

PASS_COUNT=0
FAIL_COUNT=0

pass_test() {
    printf "[PASS] %s — %s\n" "$1" "$2"
    PASS_COUNT=$((PASS_COUNT + 1))
}

fail_test() {
    printf "[FAIL] %s — %s\n" "$1" "$2" >&2
    FAIL_COUNT=$((FAIL_COUNT + 1))
}

# Helper to create an isolated mock docker binary in a fresh directory
make_mock_bin() {
    local dir="$1"
    local name="$2"
    local body="$3"
    mkdir -p "$dir"
    cat > "${dir}/${name}" <<EOF
#!/usr/bin/env bash
${body}
EOF
    chmod +x "${dir}/${name}"
}

printf "=== T1 Unit Regression Tests (UT01-UT24) ===\n"

# ------------------------------------------------------------------------------
# UT01: Bash zero-to-one counter increment does not abort under set -e
# ------------------------------------------------------------------------------
if bash -c '
    set -euo pipefail
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"
    c=0
    c="$(kiq_inc "$c")"
    c=$((c + 1))
    [ "$c" -eq 2 ]
'; then
    pass_test "UT01" "Zero-to-one counter increment succeeds under set -euo pipefail"
else
    fail_test "UT01" "Zero-to-one counter increment failed"
fi

# ------------------------------------------------------------------------------
# UT02: Successful readiness loop returns success
# ------------------------------------------------------------------------------
UT02_DIR="${TMP_BASE}/ut02"
export KIQ_STATE_DIR="${TMP_BASE}/kiq_state"
make_mock_bin "$UT02_DIR" "docker" '
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.29.0"; exit 0; fi
if [ "$1" = "info" ]; then
    [[ "$*" == *"{{.ID}}"* ]] && { echo "daemon-ut02"; exit 0; }
    echo "linux|x86_64|8|17179869184|/var/lib/docker|overlay2|Ubuntu 22.04"
    exit 0
fi
if [ "$1" = "context" ] && [ "$2" = "show" ]; then echo "default"; exit 0; fi
if [ "$1" = "context" ] && [ "$2" = "inspect" ]; then echo "unix:///var/run/docker.sock"; exit 0; fi
if [ "$1" = "image" ] && [ "$2" = "inspect" ]; then exit 0; fi
if [ "$1" = "network" ] && [ "$2" = "ls" ]; then exit 0; fi
if [ "$1" = "volume" ] && [ "$2" = "ls" ]; then exit 0; fi
if [ "$1" = "ps" ]; then
    for s in "$@"; do
        if [[ "$s" == *"working_dir"* ]]; then echo "'"${REPO_ROOT}"'"; exit 0; fi
        if [[ "$s" == *"{{.Label \"com.docker.compose.service\"}}"* ]]; then
            printf "zookeeper-1|running|Up 10s (healthy)|c1\n"
            printf "zookeeper-2|running|Up 10s (healthy)|c2\n"
            printf "zookeeper-3|running|Up 10s (healthy)|c3\n"
            printf "kafka-1|running|Up 10s (healthy)|c4\n"
            printf "kafka-2|running|Up 10s (healthy)|c5\n"
            printf "kafka-3|running|Up 10s (healthy)|c6\n"
            printf "kafka-ui|running|Up 10s (healthy)|c7\n"
            printf "jmx-exporter|running|Up 10s|c8\n"
            exit 0
        fi
    done
    exit 0
fi
if [ "$1" = "stats" ]; then echo "1.2%|512MiB / 2GiB"; exit 0; fi
if [ "$1" = "run" ]; then
    # Storage df probe
    printf "Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/vda1 104857600 10485760 94371840 10%% /var/lib/kafka/data\n"
    exit 0
fi
if [ "$1" = "compose" ]; then
    case "$*" in
        *"config --quiet"*) exit 0 ;;
        *" up -d "*) exit 0 ;;
        *"exec -T zookeeper-1"*) printf "Zookeeper version: 3.8\nMode: leader\n"; exit 0 ;;
        *"exec -T zookeeper-2"*) printf "Zookeeper version: 3.8\nMode: follower\n"; exit 0 ;;
        *"exec -T zookeeper-3"*) printf "Zookeeper version: 3.8\nMode: follower\n"; exit 0 ;;
        *"kafka-broker-api-versions"*)
            printf "kafka-1:19092 (id: 1 rack: rack-1) -> (ApiVersion)\n"
            printf "kafka-2:19093 (id: 2 rack: rack-2) -> (ApiVersion)\n"
            printf "kafka-3:19094 (id: 3 rack: rack-3) -> (ApiVersion)\n"
            exit 0 ;;
        *"kafka-cluster cluster-id"*) printf "Cluster ID: mock-cluster-ut02\n"; exit 0 ;;
        *"kafka-topics"*"--under-replicated-partitions"*) exit 0 ;;
        *"kafka-topics"*"--unavailable-partitions"*) exit 0 ;;
        *"kafka-topics"*"--under-min-isr-partitions"*) exit 0 ;;
        *"kafka-topics"*"--list"*) exit 0 ;;
        *"kafka-topics"*"--create"*) exit 0 ;;
        *"kafka-topics"*"--describe"*"kiq-readiness-probe-"*)
            printf "Topic: kiq-readiness-probe-ut02run TopicId: x PartitionCount: 3 ReplicationFactor: 3 Configs: min.insync.replicas=2\n"
            printf "Topic: kiq-readiness-probe-ut02run Partition: 0 Leader: 1 Replicas: 1,2,3 Isr: 1,2,3\n"
            printf "Topic: kiq-readiness-probe-ut02run Partition: 1 Leader: 2 Replicas: 2,3,1 Isr: 2,3,1\n"
            printf "Topic: kiq-readiness-probe-ut02run Partition: 2 Leader: 3 Replicas: 3,1,2 Isr: 3,1,2\n"
            exit 0 ;;
        *"kafka-topics"*"--delete"*) exit 0 ;;
        *"kafka-console-producer"*) cat >/dev/null; exit 0 ;;
        *"kafka-console-consumer"*) printf "kiq-pr01-probe:ut02run:ok\n"; exit 0 ;;
        *"kafka-consumer-groups"*) exit 0 ;;
        *"df -Ph"*) printf "Filesystem Size Used Avail Use%% Mounted on\n/dev/vda1 100G 10G 90G 10%% /var/lib/kafka/data\n"; exit 0 ;;
    esac
fi
exit 0
'
if KIQ_DOCKER_BIN="${UT02_DIR}/docker" \
   COMPOSE_PROJECT_NAME="ut02-proj" \
   KIQ_PROBE_RUN_ID="ut02run" \
   PREFLIGHT_SKIP_HOST_PORT_BIND_TEST="true" \
   ZK_STARTUP_TIMEOUT_SECONDS=10 \
   KAFKA_STARTUP_TIMEOUT_SECONDS=10 \
   READINESS_PROBE_TIMEOUT_SECONDS=10 \
   READINESS_POLL_INTERVAL_SECONDS=1 \
   "${REPO_ROOT}/scripts/start-cluster.sh" >/dev/null 2>&1; then
    pass_test "UT02" "Successful 11-stage startup & readiness loop returns exit 0"
else
    fail_test "UT02" "Expected start-cluster.sh to succeed with healthy mocked runtime"
fi

# ------------------------------------------------------------------------------
# UT03: Readiness timeout returns nonzero and suppresses success banner
# ------------------------------------------------------------------------------
UT03_DIR="${TMP_BASE}/ut03"
make_mock_bin "$UT03_DIR" "docker" '
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.29.0"; exit 0; fi
if [ "$1" = "info" ]; then
    [[ "$*" == *"{{.ID}}"* ]] && { echo "daemon-ut03"; exit 0; }
    echo "linux|x86_64|8|17179869184|/var/lib/docker|overlay2|Ubuntu 22.04"
    exit 0
fi
if [ "$1" = "context" ] && [ "$2" = "show" ]; then echo "default"; exit 0; fi
if [ "$1" = "context" ] && [ "$2" = "inspect" ]; then echo "unix:///var/run/docker.sock"; exit 0; fi
if [ "$1" = "image" ] && [ "$2" = "inspect" ]; then exit 0; fi
if [ "$1" = "network" ] && [ "$2" = "ls" ]; then exit 0; fi
if [ "$1" = "volume" ] && [ "$2" = "ls" ]; then exit 0; fi
if [ "$1" = "ps" ]; then exit 0; fi
if [ "$1" = "run" ]; then
    printf "Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/vda1 104857600 10485760 94371840 10%% /var/lib/kafka/data\n"
    exit 0
fi
if [ "$1" = "compose" ]; then
    case "$*" in
        *"config --quiet"*) exit 0 ;;
        *" up -d "*) exit 0 ;;
        *"exec -T zookeeper-"*) exit 1 ;;
    esac
fi
exit 1
'
ut03_out=""
ut03_rc=0
if ut03_out="$(KIQ_DOCKER_BIN="${UT03_DIR}/docker" \
   COMPOSE_PROJECT_NAME="ut03-proj" \
   PREFLIGHT_SKIP_HOST_PORT_BIND_TEST="true" \
   ZK_STARTUP_TIMEOUT_SECONDS=2 \
   READINESS_POLL_INTERVAL_SECONDS=1 \
   "${REPO_ROOT}/scripts/start-cluster.sh" 2>&1)"; then
    ut03_rc=0
else
    ut03_rc=$?
fi
if [ "$ut03_rc" -ne 0 ] && ! printf "%s" "$ut03_out" | grep -q "Cluster Ready"; then
    pass_test "UT03" "Readiness timeout returns nonzero (${ut03_rc}) without false success banner"
else
    fail_test "UT03" "Readiness timeout returned rc=${ut03_rc} or printed false success banner"
fi

# ------------------------------------------------------------------------------
# UT04: Hanging command respects bounded deadline
# ------------------------------------------------------------------------------
t_start="$(date +%s)"
ut04_rc=0
if bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_run_with_timeout 2 sleep 30'; then
    ut04_rc=0
else
    ut04_rc=$?
fi
t_elapsed=$(($(date +%s) - t_start))
if [ "$ut04_rc" -eq 124 ] && [ "$t_elapsed" -le 6 ]; then
    pass_test "UT04" "Hanging command terminated by bounded deadline (rc=124 in ${t_elapsed}s)"
else
    fail_test "UT04" "Hanging command failed deadline check (rc=${ut04_rc}, elapsed=${t_elapsed}s)"
fi

# ------------------------------------------------------------------------------
# UT05 & UT06: Required command failure propagates (UNKNOWN exit 2) vs valid 0 records (HEALTHY exit 0)
# ------------------------------------------------------------------------------
UT05_DIR="${TMP_BASE}/ut05"
make_mock_bin "$UT05_DIR" "docker" '
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.29.0"; exit 0; fi
if [ "$1" = "ps" ]; then
    for s in "$@"; do
        if [[ "$s" == *"working_dir"* ]]; then echo "'"${REPO_ROOT}"'"; exit 0; fi
    done
    printf "zookeeper-1|running|Up 10s (healthy)|c1\n"
    printf "zookeeper-2|running|Up 10s (healthy)|c2\n"
    printf "zookeeper-3|running|Up 10s (healthy)|c3\n"
    printf "kafka-1|running|Up 10s (healthy)|c4\n"
    printf "kafka-2|running|Up 10s (healthy)|c5\n"
    printf "kafka-3|running|Up 10s (healthy)|c6\n"
    printf "kafka-ui|running|Up 10s (healthy)|c7\n"
    printf "jmx-exporter|running|Up 10s|c8\n"
    exit 0
fi
if [ "$1" = "stats" ]; then echo "0.5%|400MiB / 2GiB"; exit 0; fi
if [ "$1" = "compose" ]; then
    case "$*" in
        *"exec -T zookeeper-1"*) printf "Mode: leader\n"; exit 0 ;;
        *"exec -T zookeeper-2"*) printf "Mode: follower\n"; exit 0 ;;
        *"exec -T zookeeper-3"*) printf "Mode: follower\n"; exit 0 ;;
        *"kafka-broker-api-versions"*)
            printf "kafka-1:19092 (id: 1 rack: rack-1) -> (ApiVersion)\n"
            printf "kafka-2:19093 (id: 2 rack: rack-2) -> (ApiVersion)\n"
            printf "kafka-3:19094 (id: 3 rack: rack-3) -> (ApiVersion)\n"
            exit 0 ;;
        *"kafka-cluster cluster-id"*) printf "Cluster ID: mock-cluster-ut05\n"; exit 0 ;;
        *"--under-replicated-partitions"*)
            if [ "${MOCK_FAIL_URP:-false}" = "true" ]; then
                echo "Error: Timed out waiting for a node assignment" >&2
                exit 1
            fi
            exit 0 ;;
        *"--unavailable-partitions"*) exit 0 ;;
        *"--under-min-isr-partitions"*) exit 0 ;;
        *"kafka-topics --list"*) exit 0 ;;
        *"kafka-consumer-groups --list"*) printf "orders-group\nbilling-group\n"; exit 0 ;;
        *"df -Ph"*) printf "Filesystem Size Used Avail Use%% Mounted on\n/dev/vda1 100G 10G 90G 10%% /var/lib/kafka/data\n"; exit 0 ;;
    esac
fi
exit 0
'
# UT05: URP command fails -> health-check MUST return exit 2 (UNKNOWN), NEVER 0 (HEALTHY)
ut05_rc=0
ut05_json=""
if ut05_json="$(MOCK_FAIL_URP=true KIQ_DOCKER_BIN="${UT05_DIR}/docker" COMPOSE_PROJECT_NAME="ut05-proj" "${REPO_ROOT}/scripts/health-check.sh" --json 2>/dev/null)"; then
    ut05_rc=0
else
    ut05_rc=$?
fi
if [ "$ut05_rc" -eq 2 ] && printf "%s" "$ut05_json" | grep -q '"state": "UNKNOWN"'; then
    pass_test "UT05" "Failed URP diagnostic query propagates UNKNOWN (exit 2), never false HEALTHY"
else
    fail_test "UT05" "Expected exit 2 / UNKNOWN on URP query failure, got rc=${ut05_rc}"
fi

# UT06: Zero URP records with rc=0 -> HEALTHY (exit 0) with under_replicated=0
ut06_rc=0
ut06_json=""
if ut06_json="$(MOCK_FAIL_URP=false KIQ_DOCKER_BIN="${UT05_DIR}/docker" COMPOSE_PROJECT_NAME="ut05-proj" "${REPO_ROOT}/scripts/health-check.sh" --json 2>/dev/null)"; then
    ut06_rc=0
else
    ut06_rc=$?
fi
if [ "$ut06_rc" -eq 0 ] && printf "%s" "$ut06_json" | grep -q '"under_replicated": 0'; then
    pass_test "UT06" "Legitimate zero URP records returns HEALTHY (exit 0), distinguishable from query failure"
else
    fail_test "UT06" "Expected HEALTHY (exit 0) with under_replicated=0, got rc=${ut06_rc}"
fi

# ------------------------------------------------------------------------------
# UT07: Consumer group output does not use reserved Bash GROUPS variable
# ------------------------------------------------------------------------------
if ! grep -Eq '(^|[[:space:]])GROUPS=' "${REPO_ROOT}/scripts/health-check.sh" && \
   printf "%s" "$ut06_json" | grep -q '"consumer_group_count": 2'; then
    pass_test "UT07" "Consumer group listing avoids reserved Bash GROUPS variable (count=2 parsed)"
else
    fail_test "UT07" "Consumer group handling failed GROUPS regression check"
fi

# ------------------------------------------------------------------------------
# UT08: Missing/invalid required configuration & .env injection fail validation
# ------------------------------------------------------------------------------
ut08_ok=true
# Empty project name
if bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_load_runtime_config; COMPOSE_PROJECT_NAME=""; kiq_validate_config' >/dev/null 2>&1; then
    ut08_ok=false
fi
# Wildcard 0.0.0.0 advertised host
if bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_load_runtime_config; EXTERNAL_KAFKA_1_HOST="0.0.0.0"; kiq_validate_config' >/dev/null 2>&1; then
    ut08_ok=false
fi
# Floating :latest auxiliary image
if bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_load_runtime_config; KAFKA_UI_IMAGE="provectuslabs/kafka-ui:latest"; kiq_validate_config' >/dev/null 2>&1; then
    ut08_ok=false
fi
# Command injection in .env file MUST NOT execute
INJ_MARKER="${TMP_BASE}/pwned"
INJ_ENV="${TMP_BASE}/evil.env"
printf 'EXTERNAL_KAFKA_1_HOST=$(touch %s)\n' "$INJ_MARKER" > "$INJ_ENV"
if ENV_FILE="$INJ_ENV" bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_load_runtime_config' >/dev/null 2>&1; then
    ut08_ok=false
fi
if [ -f "$INJ_MARKER" ]; then
    ut08_ok=false
fi
if [ "$ut08_ok" = "true" ]; then
    pass_test "UT08" "Invalid/missing config, 0.0.0.0 advertised host, :latest image, and .env command injection rejected"
else
    fail_test "UT08" "Configuration validation failed to reject invalid/unsafe inputs"
fi

# ------------------------------------------------------------------------------
# UT09: Invalid heap/resource relationship fails validation
# ------------------------------------------------------------------------------
ut09_ok=true
# Heap == container memory limit (no headroom)
if KAFKA_HEAP_SIZE=2G KAFKA_MEMORY_LIMIT=2G bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_load_runtime_config && kiq_validate_config' >/dev/null 2>&1; then
    ut09_ok=false
fi
# Heap > container memory limit
if KAFKA_HEAP_SIZE=4G KAFKA_MEMORY_LIMIT=2G bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_load_runtime_config && kiq_validate_config' >/dev/null 2>&1; then
    ut09_ok=false
fi
# ZK heap == ZK memory limit
if ZK_HEAP_SIZE=512M ZK_MEMORY_LIMIT=512M bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_load_runtime_config && kiq_validate_config' >/dev/null 2>&1; then
    ut09_ok=false
fi
if [ "$ut09_ok" = "true" ]; then
    pass_test "UT09" "Invalid heap vs container memory limit relationships rejected"
else
    fail_test "UT09" "Failed to reject invalid heap/container memory relationship"
fi

# ------------------------------------------------------------------------------
# UT10: Modern Compose CLI (`docker compose`) selection works
# ------------------------------------------------------------------------------
UT10_DIR="${TMP_BASE}/ut10"
make_mock_bin "$UT10_DIR" "docker" '
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.30.1"; exit 0; fi
exit 1
'
ut10_mode="$(KIQ_DOCKER_BIN="${UT10_DIR}/docker" KIQ_LEGACY_COMPOSE_BIN="/nonexistent" bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_load_runtime_config; kiq_detect_compose_cmd; echo "$KIQ_COMPOSE_MODE:$KIQ_COMPOSE_VERSION"' 2>/dev/null)"
if [ "$ut10_mode" = "plugin:2.30.1" ]; then
    pass_test "UT10" "Modern 'docker compose' CLI plugin selected (${ut10_mode})"
else
    fail_test "UT10" "Expected plugin:2.30.1, got '${ut10_mode}'"
fi

# ------------------------------------------------------------------------------
# UT11: Legacy CLI fallback (v2+ accepted with warning; v1 rejected)
# ------------------------------------------------------------------------------
UT11_DIR="${TMP_BASE}/ut11"
make_mock_bin "$UT11_DIR" "docker" '
if [ "$1" = "compose" ]; then exit 1; fi
exit 0
'
make_mock_bin "$UT11_DIR" "docker-compose-v2" 'echo "2.27.0"; exit 0'
make_mock_bin "$UT11_DIR" "docker-compose-v1" 'echo "docker-compose version 1.29.2"; exit 0'

ut11_v2="$(KIQ_DOCKER_BIN="${UT11_DIR}/docker" KIQ_LEGACY_COMPOSE_BIN="${UT11_DIR}/docker-compose-v2" bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_load_runtime_config; kiq_detect_compose_cmd 2>/dev/null; echo "$KIQ_COMPOSE_MODE:$KIQ_COMPOSE_VERSION"')"
ut11_v1_rejected=false
if ! KIQ_DOCKER_BIN="${UT11_DIR}/docker" KIQ_LEGACY_COMPOSE_BIN="${UT11_DIR}/docker-compose-v1" bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_load_runtime_config; kiq_detect_compose_cmd' >/dev/null 2>&1; then
    ut11_v1_rejected=true
fi
if [ "$ut11_v2" = "legacy:2.27.0" ] && [ "$ut11_v1_rejected" = "true" ]; then
    pass_test "UT11" "Legacy docker-compose v2+ fallback works and unsupported v1.x is rejected"
else
    fail_test "UT11" "Legacy CLI check failed (v2='${ut11_v2}', v1_rejected=${ut11_v1_rejected})"
fi

# ------------------------------------------------------------------------------
# UT12: Runtime project and environment context consistent from different CWD
# ------------------------------------------------------------------------------
ut12_out="$(cd /tmp && PROFILE=local-dev ENV_FILE="${REPO_ROOT}/tests/fixtures/custom.env" LOG_RETENTION_HOURS=36 bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_load_runtime_config; printf "%s|%s|%s|%s\n" "$KIQ_REPO_ROOT" "$COMPOSE_PROJECT_NAME" "$KAFKA_HEAP_SIZE" "$LOG_RETENTION_HOURS"')"
if [ "$ut12_out" = "${REPO_ROOT}|kiq-fixture-cluster|2G|36" ]; then
    pass_test "UT12" "Runtime root, project identity, and precedence consistent from /tmp CWD"
else
    fail_test "UT12" "Unexpected context resolution from /tmp: '${ut12_out}'"
fi

# ------------------------------------------------------------------------------
# UT13: Incorrect project identity (working_dir mismatch) prevents operations
# ------------------------------------------------------------------------------
UT13_DIR="${TMP_BASE}/ut13"
make_mock_bin "$UT13_DIR" "docker" '
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.29.0"; exit 0; fi
if [ "$1" = "info" ] && [[ "$*" == *"{{.ID}}"* ]]; then echo "daemon-ut13"; exit 0; fi
if [ "$1" = "ps" ]; then echo "/some/other/unrelated/workspace"; exit 0; fi
exit 0
'
if ! KIQ_DOCKER_BIN="${UT13_DIR}/docker" COMPOSE_PROJECT_NAME="kafka-prod-cluster" \
   "${REPO_ROOT}/scripts/stop-cluster.sh" stop >/dev/null 2>&1; then
    pass_test "UT13" "Project working_dir ownership mismatch blocks lifecycle operation"
else
    fail_test "UT13" "Expected stop-cluster.sh to abort on project identity conflict"
fi

# ------------------------------------------------------------------------------
# UT14: stop and down NEVER request volume deletion (-v / --volumes)
# ------------------------------------------------------------------------------
UT14_DIR="${TMP_BASE}/ut14"
UT14_LOG="${UT14_DIR}/docker.log"
make_mock_bin "$UT14_DIR" "docker" '
printf "%s\n" "$*" >> "'"${UT14_LOG}"'"
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.29.0"; exit 0; fi
if [ "$1" = "info" ] && [[ "$*" == *"{{.ID}}"* ]]; then echo "daemon-ut14"; exit 0; fi
if [ "$1" = "ps" ]; then
    for s in "$@"; do
        if [[ "$s" == *"working_dir"* ]]; then echo "'"${REPO_ROOT}"'"; exit 0; fi
    done
    echo "cid123"
    exit 0
fi
exit 0
'
KIQ_DOCKER_BIN="${UT14_DIR}/docker" COMPOSE_PROJECT_NAME="ut14-proj" "${REPO_ROOT}/scripts/stop-cluster.sh" stop >/dev/null 2>&1
KIQ_DOCKER_BIN="${UT14_DIR}/docker" COMPOSE_PROJECT_NAME="ut14-proj" "${REPO_ROOT}/scripts/stop-cluster.sh" down >/dev/null 2>&1
if grep -q "compose .* stop" "$UT14_LOG" && grep -q "compose .* down" "$UT14_LOG" && \
   ! grep -Eq '(^|[[:space:]])(-v|--volumes)([[:space:]]|$)' "$UT14_LOG" && \
   ! grep -q "volume rm" "$UT14_LOG"; then
    pass_test "UT14" "stop and down never pass -v/--volumes or remove volumes"
else
    fail_test "UT14" "stop/down invoked unexpected volume deletion"
fi

# ------------------------------------------------------------------------------
# UT15: Purge without explicit authorization (missing or wrong project) is rejected
# ------------------------------------------------------------------------------
ut15_ok=true
if KIQ_DOCKER_BIN="${UT14_DIR}/docker" COMPOSE_PROJECT_NAME="ut15-proj" \
   "${REPO_ROOT}/scripts/stop-cluster.sh" purge >/dev/null 2>&1; then
    ut15_ok=false
fi
if KIQ_DOCKER_BIN="${UT14_DIR}/docker" COMPOSE_PROJECT_NAME="ut15-proj" \
   "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "wrong-proj" >/dev/null 2>&1; then
    ut15_ok=false
fi
if [ "$ut15_ok" = "true" ]; then
    pass_test "UT15" "Purge without exact project confirmation rejected"
else
    fail_test "UT15" "Purge allowed missing or mismatched project confirmation"
fi

# ------------------------------------------------------------------------------
# UT16: Purge cannot target external or unrelated volumes
# ------------------------------------------------------------------------------
UT16_DIR="${TMP_BASE}/ut16"
UT16_LOG="${UT16_DIR}/docker.log"
make_mock_bin "$UT16_DIR" "docker" '
printf "%s\n" "$*" >> "'"${UT16_LOG}"'"
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.29.0"; exit 0; fi
if [ "$1" = "info" ] && [[ "$*" == *"{{.ID}}"* ]]; then echo "daemon-ut16"; exit 0; fi
if [ "$1" = "ps" ]; then
    for s in "$@"; do
        if [[ "$s" == volume=* ]]; then exit 0; fi
    done
    for s in "$@"; do
        if [[ "$s" == *"working_dir"* ]]; then echo "cid1|'"${REPO_ROOT}"'"; exit 0; fi
    done
    exit 0
fi
if [ "$1" = "compose" ] && [[ "$*" == *"config --format json"* ]]; then
    if [ "${MOCK_EXT_VOL:-false}" = "true" ]; then
        echo "{\"volumes\": {\"kafka-1-data\": {\"external\": true}}}"
    else
        echo "{\"volumes\": {\"kafka-1-data\": {\"driver\": \"local\"}}}"
    fi
    exit 0
fi
if [ "$1" = "network" ] && [ "$2" = "ls" ]; then
    exit 0
fi
if [ "$1" = "volume" ] && [ "$2" = "ls" ]; then
    printf "ut16-proj_kafka-1-data\nother-proj_kafka-1-data\nexternal_shared_vol\n"
    exit 0
fi
if [ "$1" = "volume" ] && [ "$2" = "inspect" ]; then
    vol="${@: -1}"
    case "$vol" in
        ut16-proj_kafka-1-data)
            echo "ut16-proj|kafka-1-data|"
            ;;
        other-proj_kafka-1-data)
            echo "other-proj|kafka-1-data|"
            ;;
        external_shared_vol)
            echo "||"
            ;;
    esac
    exit 0
fi
exit 0
'
# Part A: external volume in Compose config must abort purge entirely
ut16_ext_rejected=false
if ! MOCK_EXT_VOL=true KIQ_DOCKER_BIN="${UT16_DIR}/docker" COMPOSE_PROJECT_NAME="ut16-proj" \
   "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "ut16-proj" >/dev/null 2>&1; then
    ut16_ext_rejected=true
fi
# Part B: authorized purge removes ONLY owned volume and NEVER touches other-proj or external_shared_vol
: > "$UT16_LOG"
MOCK_EXT_VOL=false KIQ_DOCKER_BIN="${UT16_DIR}/docker" COMPOSE_PROJECT_NAME="ut16-proj" \
   "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "ut16-proj" >/dev/null 2>&1
if [ "$ut16_ext_rejected" = "true" ] && \
   grep -q "volume rm ut16-proj_kafka-1-data" "$UT16_LOG" && \
   ! grep -q "other-proj_kafka-1-data" "$UT16_LOG" && \
   ! grep -q "external_shared_vol" "$UT16_LOG"; then
    pass_test "UT16" "Purge blocks external volumes and removes strictly project-owned volumes only"
else
    fail_test "UT16" "Purge volume ownership guard failed"
fi

# ------------------------------------------------------------------------------
# UT17: Existing topic configuration mismatch (drift) is detected without altering
# ------------------------------------------------------------------------------
UT17_DIR="${TMP_BASE}/ut17"
UT17_LOG="${UT17_DIR}/topics.log"
make_mock_bin "$UT17_DIR" "kafka-mock" '
printf "%s\n" "$*" >> "'"${UT17_LOG}"'"
tool="$1"; shift
case "$tool:$*" in
    kafka-topics:*--list*)
        printf "high-throughput-events\nmedium-throughput-events\nlow-latency-commands\naudit-logs\nuser-state-changelog\n"
        exit 0 ;;
    kafka-topics:*--describe*high-throughput-events*)
        # Drifted partition count (6 instead of 12)!
        printf "Topic: high-throughput-events TopicId: a PartitionCount: 6 ReplicationFactor: 3 Configs: min.insync.replicas=2\n"
        exit 0 ;;
    kafka-topics:*--describe*medium-throughput-events*)
        printf "Topic: medium-throughput-events TopicId: b PartitionCount: 6 ReplicationFactor: 3 Configs: min.insync.replicas=2\n"
        exit 0 ;;
    kafka-topics:*--describe*low-latency-commands*)
        printf "Topic: low-latency-commands TopicId: c PartitionCount: 3 ReplicationFactor: 3 Configs: min.insync.replicas=2\n"
        exit 0 ;;
    kafka-topics:*--describe*audit-logs*)
        printf "Topic: audit-logs TopicId: d PartitionCount: 12 ReplicationFactor: 3 Configs: min.insync.replicas=2\n"
        exit 0 ;;
    kafka-topics:*--describe*user-state-changelog*)
        printf "Topic: user-state-changelog TopicId: e PartitionCount: 6 ReplicationFactor: 3 Configs: min.insync.replicas=2\n"
        exit 0 ;;
    kafka-configs:*high-throughput-events*)
        printf "  min.insync.replicas=1 sensitive=false\n  compression.type=lz4 sensitive=false\n  retention.ms=604800000 sensitive=false\n  segment.ms=600000 sensitive=false\n  max.message.bytes=1048576 sensitive=false\n"
        exit 0 ;;
    kafka-configs:*low-latency-commands*)
        printf "  min.insync.replicas=2 sensitive=false\n  compression.type=lz4 sensitive=false\n  retention.ms=86400000 sensitive=false\n  segment.ms=600000 sensitive=false\n  max.message.bytes=1048576 sensitive=false\n"
        exit 0 ;;
    kafka-configs:*audit-logs*)
        printf "  min.insync.replicas=2 sensitive=false\n  compression.type=lz4 sensitive=false\n  retention.ms=2592000000 sensitive=false\n  segment.ms=600000 sensitive=false\n  max.message.bytes=1048576 sensitive=false\n"
        exit 0 ;;
    kafka-configs:*user-state-changelog*)
        printf "  min.insync.replicas=2 sensitive=false\n  cleanup.policy=compact sensitive=false\n  compression.type=lz4 sensitive=false\n  segment.ms=600000 sensitive=false\n  min.cleanable.dirty.ratio=0.5 sensitive=false\n"
        exit 0 ;;
    kafka-configs:*)
        printf "  min.insync.replicas=2 sensitive=false\n  compression.type=lz4 sensitive=false\n  retention.ms=604800000 sensitive=false\n  segment.ms=600000 sensitive=false\n  max.message.bytes=1048576 sensitive=false\n"
        exit 0 ;;
esac
exit 0
'
ut17_out=""
ut17_rc=0
if ut17_out="$(KIQ_TOPICS_CMD_RUNNER="${UT17_DIR}/kafka-mock" "${REPO_ROOT}/scripts/create-topics.sh" 2>&1)"; then
    ut17_rc=0
else
    ut17_rc=$?
fi
if [ "$ut17_rc" -ne 0 ] && \
   printf "%s" "$ut17_out" | grep -q "DRIFT \[high-throughput-events\]: PartitionCount expected=12, actual=6" && \
   printf "%s" "$ut17_out" | grep -q "DRIFT \[high-throughput-events\]: config 'min.insync.replicas' expected='2', actual='1'" && \
   ! grep -Eq -- '--delete|--alter' "$UT17_LOG"; then
    pass_test "UT17" "Existing topic partition & config drift detected without deleting or altering topics"
else
    fail_test "UT17" "Topic drift detection failed (rc=${ut17_rc})"
fi

# ------------------------------------------------------------------------------
# UT18: Probe payload mismatch returns failure and cleans up ONLY its probe topic
# ------------------------------------------------------------------------------
UT18_DIR="${TMP_BASE}/ut18"
UT18_LOG="${UT18_DIR}/probe.log"
make_mock_bin "$UT18_DIR" "probe-mock" '
printf "%s\n" "$*" >> "'"${UT18_LOG}"'"
tool="$1"; shift
case "$tool:$*" in
    kafka-broker-api-versions:*)
        printf "kafka-1:19092 (id: 1 rack: rack-1) -> (ApiVersion)\n"
        printf "kafka-2:19093 (id: 2 rack: rack-2) -> (ApiVersion)\n"
        printf "kafka-3:19094 (id: 3 rack: rack-3) -> (ApiVersion)\n"
        exit 0 ;;
    kafka-cluster:*) printf "Cluster ID: mock-cid-18\n"; exit 0 ;;
    kafka-topics:*--create*) exit 0 ;;
    kafka-topics:*--describe*)
        t_name="$(echo "$*" | awk "{for(i=1;i<=NF;i++) if(\$i==\"--topic\"){print \$(i+1); exit}}")"
        printf "Topic: %s TopicId: x PartitionCount: 3 ReplicationFactor: 3 Configs: min.insync.replicas=2\n" "$t_name"
        printf "Topic: %s Partition: 0 Leader: 1 Replicas: 1,2,3 Isr: 1,2,3\n" "$t_name"
        printf "Topic: %s Partition: 1 Leader: 2 Replicas: 2,3,1 Isr: 2,3,1\n" "$t_name"
        printf "Topic: %s Partition: 2 Leader: 3 Replicas: 3,1,2 Isr: 3,1,2\n" "$t_name"
        exit 0 ;;
    kafka-topics:*--list*) exit 0 ;;
    kafka-console-producer:*) cat >/dev/null; exit 0 ;;
    kafka-console-consumer:*)
        if [ "${MOCK_PROBE_MODE:-mismatch}" = "mismatch" ]; then
            printf "corrupted-wrong-payload\n"
            exit 0
        elif [ "${MOCK_PROBE_MODE:-}" = "timeout" ]; then
            sleep 15
            exit 0
        fi
        printf "kiq-pr01-probe:run20:ok\n"
        exit 0 ;;
    kafka-topics:*--delete*) exit 0 ;;
esac
exit 0
'
ut18_rc=0
ut18_json=""
if ut18_json="$(MOCK_PROBE_MODE=mismatch KIQ_PROBE_RUN_ID="run18" KIQ_PROBE_CMD_RUNNER="${UT18_DIR}/probe-mock" \
   "${REPO_ROOT}/scripts/readiness-probe.sh" --mode external --expected-cluster-id "mock-cid-18" --bootstrap-servers "b1:9092,b2:9093,b3:9094" --json 2>/dev/null)"; then
    ut18_rc=0
else
    ut18_rc=$?
fi
if [ "$ut18_rc" -eq 1 ] && printf "%s" "$ut18_json" | grep -q '"failed_stage": "payload_mismatch"' && \
   grep -q -- "--delete --topic kiq-readiness-probe-run18" "$UT18_LOG"; then
    pass_test "UT18" "Probe payload mismatch returns exit 1 and cleans up temporary topic"
else
    fail_test "UT18" "Probe payload mismatch check failed (rc=${ut18_rc})"
fi

# ------------------------------------------------------------------------------
# UT19: Probe timeout returns failure within bounded deadline
# ------------------------------------------------------------------------------
t_start="$(date +%s)"
ut19_rc=0
ut19_json=""
if ut19_json="$(MOCK_PROBE_MODE=timeout KIQ_PROBE_RUN_ID="run19" KIQ_PROBE_CMD_RUNNER="${UT18_DIR}/probe-mock" \
   READINESS_PROBE_TIMEOUT_SECONDS=3 COMMAND_TIMEOUT_SECONDS=2 \
   "${REPO_ROOT}/scripts/readiness-probe.sh" --mode external --expected-cluster-id "mock-cid-18" --bootstrap-servers "b1:9092,b2:9093,b3:9094" --json 2>/dev/null)"; then
    ut19_rc=0
else
    ut19_rc=$?
fi
t_elapsed=$(($(date +%s) - t_start))
if [ "$ut19_rc" -eq 1 ] && [ "$t_elapsed" -le 10 ] && printf "%s" "$ut19_json" | grep -q '"failed_stage": "consume_timeout"'; then
    pass_test "UT19" "Probe consume timeout returns exit 1 within bounded deadline (${t_elapsed}s)"
else
    fail_test "UT19" "Probe timeout check failed (rc=${ut19_rc}, elapsed=${t_elapsed}s)"
fi

# ------------------------------------------------------------------------------
# UT20: Probe cleanup cannot delete unrelated topics or accept invalid run IDs
# ------------------------------------------------------------------------------
: > "$UT18_LOG"
ut20_bad_id_rejected=false
if ! KIQ_PROBE_RUN_ID="bad;rm-rf/*" KIQ_PROBE_CMD_RUNNER="${UT18_DIR}/probe-mock" \
   "${REPO_ROOT}/scripts/readiness-probe.sh" --mode external --expected-cluster-id "mock-cid-18" --bootstrap-servers "b1:9092" --json >/dev/null 2>&1; then
    ut20_bad_id_rejected=true
fi
MOCK_PROBE_MODE=ok KIQ_PROBE_RUN_ID="run20" KIQ_PROBE_CMD_RUNNER="${UT18_DIR}/probe-mock" \
   "${REPO_ROOT}/scripts/readiness-probe.sh" --mode external --expected-cluster-id "mock-cid-18" --bootstrap-servers "b1:9092,b2:9093,b3:9094" --json >/dev/null 2>&1
del_lines="$(grep -- "--delete" "$UT18_LOG" || true)"
if [ "$ut20_bad_id_rejected" = "true" ] && \
   [ "$(printf "%s\n" "$del_lines" | awk 'NF{c++} END{print c+0}')" -eq 1 ] && \
   printf "%s" "$del_lines" | grep -q -- "--delete --topic kiq-readiness-probe-run20" && \
   ! printf "%s" "$del_lines" | grep -q '\*'; then
    pass_test "UT20" "Probe cleanup strictly scoped to exact kiq-readiness-probe-<run_id> topic"
else
    fail_test "UT20" "Probe cleanup scope check failed"
fi

# ------------------------------------------------------------------------------
# UT21: One stopped broker causes strict health failure (DEGRADED, exit 1)
# ------------------------------------------------------------------------------
UT21_DIR="${TMP_BASE}/ut21"
make_mock_bin "$UT21_DIR" "docker" '
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.29.0"; exit 0; fi
if [ "$1" = "ps" ]; then
    for s in "$@"; do
        if [[ "$s" == *"working_dir"* ]]; then echo "'"${REPO_ROOT}"'"; exit 0; fi
    done
    printf "zookeeper-1|running|Up 10s (healthy)|c1\n"
    printf "zookeeper-2|running|Up 10s (healthy)|c2\n"
    printf "zookeeper-3|running|Up 10s (healthy)|c3\n"
    printf "kafka-1|running|Up 10s (healthy)|c4\n"
    printf "kafka-2|running|Up 10s (healthy)|c5\n"
    printf "kafka-3|exited|Exited (0) 2s ago|c6\n"
    exit 0
fi
if [ "$1" = "stats" ]; then echo "0.5%|400MiB / 2GiB"; exit 0; fi
if [ "$1" = "compose" ]; then
    case "$*" in
        *"exec -T zookeeper-1"*) printf "Mode: leader\n"; exit 0 ;;
        *"exec -T zookeeper-2"*) printf "Mode: follower\n"; exit 0 ;;
        *"exec -T zookeeper-3"*) printf "Mode: follower\n"; exit 0 ;;
        *"kafka-broker-api-versions"*)
            printf "kafka-1:19092 (id: 1 rack: rack-1) -> (ApiVersion)\n"
            printf "kafka-2:19093 (id: 2 rack: rack-2) -> (ApiVersion)\n"
            exit 0 ;;
        *"kafka-cluster cluster-id"*) printf "Cluster ID: mock-cluster-ut21\n"; exit 0 ;;
        *"--under-replicated-partitions"*) printf "Topic: t Partition: 0 Leader: 1 Replicas: 1,2,3 Isr: 1,2\n"; exit 0 ;;
        *"--unavailable-partitions"*) exit 0 ;;
        *"--under-min-isr-partitions"*) exit 0 ;;
        *"kafka-topics --list"*) printf "t\n"; exit 0 ;;
        *"kafka-consumer-groups --list"*) exit 0 ;;
        *"df -Ph"*) printf "Filesystem Size Used Avail Use%% Mounted on\n/dev/vda1 100G 10G 90G 10%% /var/lib/kafka/data\n"; exit 0 ;;
    esac
fi
exit 0
'
ut21_rc=0
ut21_json=""
if ut21_json="$(KIQ_DOCKER_BIN="${UT21_DIR}/docker" COMPOSE_PROJECT_NAME="ut21-proj" "${REPO_ROOT}/scripts/health-check.sh" --json 2>/dev/null)"; then
    ut21_rc=0
else
    ut21_rc=$?
fi
if [ "$ut21_rc" -eq 1 ] && printf "%s" "$ut21_json" | grep -q '"state": "DEGRADED"' && \
   printf "%s" "$ut21_json" | grep -q '"under_replicated": 1'; then
    pass_test "UT21" "One stopped broker + URP=1 produces strict DEGRADED (exit 1)"
else
    fail_test "UT21" "Expected DEGRADED (exit 1) for 1-broker outage, got rc=${ut21_rc}"
fi

# ------------------------------------------------------------------------------
# UT22: Offline / under-min-ISR partitions produce UNHEALTHY (exit 1)
# ------------------------------------------------------------------------------
UT22_DIR="${TMP_BASE}/ut22"
make_mock_bin "$UT22_DIR" "docker" '
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.29.0"; exit 0; fi
if [ "$1" = "ps" ]; then
    for s in "$@"; do
        if [[ "$s" == *"working_dir"* ]]; then echo "'"${REPO_ROOT}"'"; exit 0; fi
    done
    printf "zookeeper-1|running|Up 10s (healthy)|c1\n"
    printf "zookeeper-2|running|Up 10s (healthy)|c2\n"
    printf "zookeeper-3|running|Up 10s (healthy)|c3\n"
    printf "kafka-1|running|Up 10s (healthy)|c4\n"
    printf "kafka-2|running|Up 10s (healthy)|c5\n"
    printf "kafka-3|running|Up 10s (healthy)|c6\n"
    exit 0
fi
if [ "$1" = "stats" ]; then echo "0.5%|400MiB / 2GiB"; exit 0; fi
if [ "$1" = "compose" ]; then
    case "$*" in
        *"exec -T zookeeper-1"*) printf "Mode: leader\n"; exit 0 ;;
        *"exec -T zookeeper-2"*) printf "Mode: follower\n"; exit 0 ;;
        *"exec -T zookeeper-3"*) printf "Mode: follower\n"; exit 0 ;;
        *"kafka-broker-api-versions"*)
            printf "kafka-1:19092 (id: 1 rack: rack-1) -> (ApiVersion)\n"
            printf "kafka-2:19093 (id: 2 rack: rack-2) -> (ApiVersion)\n"
            printf "kafka-3:19094 (id: 3 rack: rack-3) -> (ApiVersion)\n"
            exit 0 ;;
        *"kafka-cluster cluster-id"*) printf "Cluster ID: mock-cluster-ut22\n"; exit 0 ;;
        *"--under-replicated-partitions"*) printf "Topic: t Partition: 0 Leader: none Replicas: 1,2,3 Isr: \n"; exit 0 ;;
        *"--unavailable-partitions"*) printf "Topic: t Partition: 0 Leader: none Replicas: 1,2,3 Isr: \n"; exit 0 ;;
        *"--under-min-isr-partitions"*) printf "Topic: t Partition: 0 Leader: none Replicas: 1,2,3 Isr: \n"; exit 0 ;;
        *"kafka-topics --list"*) printf "t\n"; exit 0 ;;
        *"kafka-consumer-groups --list"*) exit 0 ;;
        *"df -Ph"*) printf "Filesystem Size Used Avail Use%% Mounted on\n/dev/vda1 100G 10G 90G 10%% /var/lib/kafka/data\n"; exit 0 ;;
    esac
fi
exit 0
'
ut22_rc=0
ut22_json=""
if ut22_json="$(KIQ_DOCKER_BIN="${UT22_DIR}/docker" COMPOSE_PROJECT_NAME="ut22-proj" "${REPO_ROOT}/scripts/health-check.sh" --json 2>/dev/null)"; then
    ut22_rc=0
else
    ut22_rc=$?
fi
if [ "$ut22_rc" -eq 1 ] && printf "%s" "$ut22_json" | grep -q '"state": "UNHEALTHY"' && \
   printf "%s" "$ut22_json" | grep -q '"offline": 1'; then
    pass_test "UT22" "Offline / under-min-ISR partitions produce UNHEALTHY (exit 1)"
else
    fail_test "UT22" "Expected UNHEALTHY (exit 1) for offline partition, got rc=${ut22_rc}"
fi

# ------------------------------------------------------------------------------
# UT23: Preflight reports UNKNOWN for unmeasurable Docker storage & FATAL for daemon/image failures
# ------------------------------------------------------------------------------
UT23_DIR="${TMP_BASE}/ut23"
make_mock_bin "$UT23_DIR" "docker-unknown-storage" '
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.29.0"; exit 0; fi
if [ "$1" = "info" ]; then echo "linux|aarch64|8|17179869184|/var/lib/docker|overlay2|Docker Desktop"; exit 0; fi
if [ "$1" = "context" ] && [ "$2" = "show" ]; then echo "remote-vm"; exit 0; fi
if [ "$1" = "compose" ] && [[ "$*" == *"config --quiet"* ]]; then exit 0; fi
if [ "$1" = "image" ] && [ "$2" = "inspect" ]; then exit 0; fi
if [ "$1" = "ps" ] || [ "$1" = "network" ] || [ "$1" = "volume" ]; then exit 0; fi
exit 0
'
make_mock_bin "$UT23_DIR" "docker-down" 'echo "Cannot connect to the Docker daemon" >&2; exit 1'
make_mock_bin "$UT23_DIR" "docker-missing-img" '
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.29.0"; exit 0; fi
if [ "$1" = "info" ]; then echo "linux|x86_64|8|17179869184|/var/lib/docker|overlay2|Ubuntu 22.04"; exit 0; fi
if [ "$1" = "context" ] && [ "$2" = "show" ]; then echo "default"; exit 0; fi
if [ "$1" = "context" ] && [ "$2" = "inspect" ]; then echo "unix:///var/run/docker.sock"; exit 0; fi
if [ "$1" = "compose" ] && [[ "$*" == *"config --quiet"* ]]; then exit 0; fi
if [ "$1" = "image" ] && [ "$2" = "inspect" ]; then exit 1; fi
if [ "$1" = "manifest" ] && [ "$2" = "inspect" ]; then echo "no such manifest" >&2; exit 1; fi
if [ "$1" = "ps" ] || [ "$1" = "network" ] || [ "$1" = "volume" ]; then exit 0; fi
exit 0
'
ut23_json="$(KIQ_DOCKER_BIN="${UT23_DIR}/docker-unknown-storage" PREFLIGHT_DISABLE_STORAGE_PROBE=true PREFLIGHT_SKIP_HOST_PORT_BIND_TEST=true COMPOSE_PROJECT_NAME="ut23-proj" "${REPO_ROOT}/scripts/preflight.sh" --json 2>/dev/null || true)"
ut23_down_rc=0
KIQ_DOCKER_BIN="${UT23_DIR}/docker-down" COMPOSE_PROJECT_NAME="ut23-proj" "${REPO_ROOT}/scripts/preflight.sh" --json >/dev/null 2>&1 || ut23_down_rc=$?
ut23_img_rc=0
KIQ_DOCKER_BIN="${UT23_DIR}/docker-missing-img" PREFLIGHT_DISABLE_STORAGE_PROBE=true PREFLIGHT_SKIP_HOST_PORT_BIND_TEST=true COMPOSE_PROJECT_NAME="ut23-proj" "${REPO_ROOT}/scripts/preflight.sh" --json >/dev/null 2>&1 || ut23_img_rc=$?

if printf "%s" "$ut23_json" | grep -q '"id": "docker_storage"' && \
   printf "%s" "$ut23_json" | grep -q '"status": "UNKNOWN"' && \
   [ "$ut23_down_rc" -eq 1 ] && [ "$ut23_img_rc" -eq 1 ]; then
    pass_test "UT23" "Preflight reports UNKNOWN when storage unmeasurable and FATAL for daemon/image failures"
else
    fail_test "UT23" "Preflight negative/UNKNOWN check failed (down_rc=${ut23_down_rc}, img_rc=${ut23_img_rc})"
fi

# ------------------------------------------------------------------------------
# UT24: Readiness probe detects unreachable/invalid advertised external endpoint (NET04 logic)
# ------------------------------------------------------------------------------
UT24_DIR="${TMP_BASE}/ut24"
make_mock_bin "$UT24_DIR" "probe-bad-ep" '
tool="$1"; shift
if [ "$tool" = "kafka-broker-api-versions" ]; then
    case "$*" in
        *"10.99.99.99:9092"*)
            printf "0.0.0.0:9092 (id: 1 rack: rack-1) -> (ApiVersion)\n"
            printf "10.99.99.99:9093 (id: 2 rack: rack-2) -> (ApiVersion)\n"
            printf "10.99.99.99:9094 (id: 3 rack: rack-3) -> (ApiVersion)\n"
            exit 0 ;;
        *"10.88.88.88:9092,10.88.88.88:9093"*)
            printf "unreachable-broker:9092 (id: 1 rack: rack-1) -> (ApiVersion)\n"
            printf "10.88.88.88:9093 (id: 2 rack: rack-2) -> (ApiVersion)\n"
            printf "10.88.88.88:9094 (id: 3 rack: rack-3) -> (ApiVersion)\n"
            exit 0 ;;
        *"unreachable-broker:9092"*)
            echo "Connection to node -1 (unreachable-broker:9092) could not be established" >&2
            exit 1 ;;
    esac
fi
exit 0
'
ut24_zero_rc=0
ut24_zero_json="$(KIQ_PROBE_CMD_RUNNER="${UT24_DIR}/probe-bad-ep" "${REPO_ROOT}/scripts/readiness-probe.sh" --mode external --expected-cluster-id "cid-24" --bootstrap-servers "10.99.99.99:9092" --json 2>/dev/null)" || ut24_zero_rc=$?
ut24_unreach_rc=0
ut24_unreach_json="$(KIQ_PROBE_CMD_RUNNER="${UT24_DIR}/probe-bad-ep" "${REPO_ROOT}/scripts/readiness-probe.sh" --mode external --expected-cluster-id "cid-24" --bootstrap-servers "10.88.88.88:9092,10.88.88.88:9093" --json 2>/dev/null)" || ut24_unreach_rc=$?

if [ "$ut24_zero_rc" -eq 1 ] && printf "%s" "$ut24_zero_json" | grep -q '"failed_stage": "advertised_endpoint"' && \
   [ "$ut24_unreach_rc" -eq 1 ] && printf "%s" "$ut24_unreach_json" | grep -q '"failed_stage": "advertised_endpoint"'; then
    pass_test "UT24" "Readiness probe rejects 0.0.0.0 and unreachable advertised endpoints (exit 1)"
else
    fail_test "UT24" "Advertised endpoint negative probe failed (zero_rc=${ut24_zero_rc}, unreach_rc=${ut24_unreach_rc})"
fi

printf "\nT1 Unit Summary: passed=%d failed=%d\n" "$PASS_COUNT" "$FAIL_COUNT"
if [ "$FAIL_COUNT" -gt 0 ]; then
    exit 1
fi
exit 0
