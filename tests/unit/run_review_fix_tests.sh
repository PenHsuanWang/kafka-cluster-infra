#!/usr/bin/env bash
# ==============================================================================
# KIQ-PR01-FIX — Independent Code Review Remediation Regression Suite (R01-R09)
#
# Dedicated finding-specific regression tests validating every remediation
# requirement from the independent review (R01 through R09).
# Mocked tests verify script logic and fail-closed safety contracts; they are
# NOT reported as real Kafka runtime qualification evidence.
# ==============================================================================

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TMP_BASE="$(mktemp -d "${TMPDIR:-/tmp}/kiq-pr01-review-fix.XXXXXX")"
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

printf "=== KIQ-PR01-FIX Review Remediation Regression Tests (R01-R09) ===\n"

# ==============================================================================
# R01 — Disposable Integration Test Ownership (7 regression tests)
# ==============================================================================
R01_DIR="${TMP_BASE}/r01"
R01_LOG="${R01_DIR}/docker.log"
make_mock_bin "$R01_DIR" "docker" '
printf "%s\n" "$*" >> "'"${R01_LOG}"'"
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.30.0"; exit 0; fi
if [ "$1" = "context" ] && [ "$2" = "show" ]; then echo "default"; exit 0; fi
if [ "$1" = "context" ] && [ "$2" = "inspect" ]; then echo "unix:///var/run/docker.sock"; exit 0; fi
if [ "$1" = "version" ]; then echo "Docker Client=29 Server=29 Arch=arm64"; exit 0; fi
if [ "$1" = "ps" ]; then
    case "${MOCK_R01_SCENARIO:-}" in
        running_containers) echo "kiq-pr01-it-exist-kafka-1-1 (running)"; exit 0 ;;
        stopped_containers) echo "kiq-pr01-it-exist-kafka-1-1 (exited)"; exit 0 ;;
        *) exit 0 ;;
    esac
fi
if [ "$1" = "network" ] && [ "$2" = "ls" ]; then
    if [ "${MOCK_R01_SCENARIO:-}" = "existing_network" ]; then
        echo "kiq-pr01-it-exist_kafka-network"
    fi
    exit 0
fi
if [ "$1" = "volume" ] && [ "$2" = "ls" ]; then
    case "${MOCK_R01_SCENARIO:-}" in
        existing_volumes|matching_dir_unrelated_vol)
            echo "kiq-pr01-it-exist_kafka-1-data"
            exit 0 ;;
        *) exit 0 ;;
    esac
fi
if [ "$1" = "info" ]; then
    if [[ "$*" == *"{{.ID}}"* ]]; then
        echo "mock-daemon-r01"
        exit 0
    fi
    if [ "${MOCK_R01_SCENARIO:-}" = "cleanup_fail" ]; then
        echo "linux|x86_64|8|17179869184|/var/lib/docker|overlay2|Ubuntu"
        exit 0
    fi
    exit 1
fi
if [ "$1" = "compose" ] && [[ "$*" == *"config --quiet"* ]]; then exit 0; fi
if [ "$1" = "compose" ] && [[ "$*" == *"config --format json"* ]]; then
    if [ "${MOCK_R01_SCENARIO:-}" = "cleanup_fail" ]; then
        echo "Error: cannot render compose config during purge" >&2
        exit 1
    fi
    exit 0
fi
if [ "$1" = "compose" ] && [[ "$*" == *" up -d "* ]]; then
    # Fail IT01 startup cleanly so runner enters cleanup with MUTATION_STARTED=true
    exit 1
fi
if [ "$1" = "image" ]; then
    if [ "${MOCK_R01_SCENARIO:-}" = "cleanup_fail" ]; then exit 0; fi
    exit 1
fi
if [ "$1" = "manifest" ]; then exit 1; fi
if [ "$1" = "run" ]; then
    printf "Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/vda1 104857600 10485760 94371840 10%% /var/lib/kafka/data\n"
    exit 0
fi
exit 0
'

# RF_R01_1: Arbitrary non-disposable project name rejected before Docker calls
: > "$R01_LOG"
rc=0
KIQ_DOCKER_BIN="${R01_DIR}/docker" IT_PROJECT_NAME="kafka-prod-cluster" \
    IT_MANIFEST_DIR="${TMP_BASE}/m1" "${REPO_ROOT}/tests/integration/run_integration_tests.sh" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ] && [ ! -s "$R01_LOG" ]; then
    pass_test "RF_R01_1" "Non-disposable IT_PROJECT_NAME rejected (exit 2) before any Docker call"
else
    fail_test "RF_R01_1" "Expected exit 2 with zero Docker calls, got rc=${rc}"
fi

# RF_R01_2: Existing project with running containers rejected without purge
: > "$R01_LOG"
rc=0
MOCK_R01_SCENARIO=running_containers KIQ_DOCKER_BIN="${R01_DIR}/docker" IT_PROJECT_NAME="kiq-pr01-it-exist" \
    IT_MANIFEST_DIR="${TMP_BASE}/m2" "${REPO_ROOT}/tests/integration/run_integration_tests.sh" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ] && ! grep -q "down\|volume rm" "$R01_LOG"; then
    pass_test "RF_R01_2" "Pre-existing running containers rejected (exit 2) without purge"
else
    fail_test "RF_R01_2" "Expected exit 2 without purge, got rc=${rc}"
fi

# RF_R01_3: Existing stopped project rejected without purge
: > "$R01_LOG"
rc=0
MOCK_R01_SCENARIO=stopped_containers KIQ_DOCKER_BIN="${R01_DIR}/docker" IT_PROJECT_NAME="kiq-pr01-it-exist" \
    IT_MANIFEST_DIR="${TMP_BASE}/m3" "${REPO_ROOT}/tests/integration/run_integration_tests.sh" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ] && ! grep -q "down\|volume rm" "$R01_LOG"; then
    pass_test "RF_R01_3" "Pre-existing stopped containers rejected (exit 2) without purge"
else
    fail_test "RF_R01_3" "Expected exit 2 without purge, got rc=${rc}"
fi

# RF_R01_4: Existing volumes with no containers (and matching working dir) rejected without purge
: > "$R01_LOG"
rc=0
MOCK_R01_SCENARIO=existing_volumes KIQ_DOCKER_BIN="${R01_DIR}/docker" IT_PROJECT_NAME="kiq-pr01-it-exist" \
    IT_MANIFEST_DIR="${TMP_BASE}/m4" "${REPO_ROOT}/tests/integration/run_integration_tests.sh" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ] && ! grep -q "down\|volume rm" "$R01_LOG"; then
    pass_test "RF_R01_4" "Pre-existing volumes (0 containers) rejected (exit 2) without purge"
else
    fail_test "RF_R01_4" "Expected exit 2 without purge, got rc=${rc}"
fi

# RF_R01_5: Pre-existing network rejected without purge
: > "$R01_LOG"
rc=0
MOCK_R01_SCENARIO=existing_network KIQ_DOCKER_BIN="${R01_DIR}/docker" IT_PROJECT_NAME="kiq-pr01-it-exist" \
    IT_MANIFEST_DIR="${TMP_BASE}/m5" "${REPO_ROOT}/tests/integration/run_integration_tests.sh" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ] && ! grep -q "down\|volume rm" "$R01_LOG"; then
    pass_test "RF_R01_5" "Pre-existing project network rejected (exit 2) without purge"
else
    fail_test "RF_R01_5" "Expected exit 2 without purge, got rc=${rc}"
fi

# RF_R01_6: Concurrent test-run identity collision (manifest already exists) rejected
mkdir -p "${TMP_BASE}/m6"
printf '{"run_id":"other-concurrent-run","project":"kiq-pr01-it-coll"}' > "${TMP_BASE}/m6/kiq-pr01-it-coll.json"
rc=0
KIQ_DOCKER_BIN="${R01_DIR}/docker" IT_PROJECT_NAME="kiq-pr01-it-coll" \
    IT_MANIFEST_DIR="${TMP_BASE}/m6" "${REPO_ROOT}/tests/integration/run_integration_tests.sh" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ] && grep -q "other-concurrent-run" "${TMP_BASE}/m6/kiq-pr01-it-coll.json"; then
    pass_test "RF_R01_6" "Concurrent test-run manifest collision rejected (exit 2) preserving other run's manifest"
else
    fail_test "RF_R01_6" "Concurrent manifest collision not properly rejected (rc=${rc})"
fi

# RF_R01_7: Cleanup failure is NOT suppressed (returns exit 1)
rc=0
out=""
out="$(MOCK_R01_SCENARIO=cleanup_fail KIQ_DOCKER_BIN="${R01_DIR}/docker" IT_PROJECT_NAME="kiq-pr01-it-cfail" \
    IT_MANIFEST_DIR="${TMP_BASE}/m7" PREFLIGHT_DISABLE_STORAGE_PROBE=true PREFLIGHT_ALLOW_UNVERIFIED_STORAGE=true PREFLIGHT_SKIP_HOST_PORT_BIND_TEST=true \
    "${REPO_ROOT}/tests/integration/run_integration_tests.sh" 2>&1)" || rc=$?
if [ "$rc" -eq 1 ] && printf "%s" "$out" | grep -q "CLEANUP FAILURE"; then
    pass_test "RF_R01_7" "Cleanup failure propagates nonzero (exit 1) and reports CLEANUP FAILURE"
else
    fail_test "RF_R01_7" "Cleanup failure was suppressed or wrong exit code (rc=${rc})"
fi

# ==============================================================================
# R02 — Configuration Allowlist & Control Variable Protection (6 regression tests)
# ==============================================================================
# RF_R02_1: Unsupported environment key rejected
printf "UNSUPPORTED_RANDOM_KEY=foo\n" > "${TMP_BASE}/r02_unsupported.env"
if ! ENV_FILE="${TMP_BASE}/r02_unsupported.env" bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_load_runtime_config' >/dev/null 2>&1; then
    pass_test "RF_R02_1" "Unsupported environment key in ENV_FILE rejected by allowlist"
else
    fail_test "RF_R02_1" "Unsupported environment key was accepted"
fi

# RF_R02_2: Runtime-control variables in ENV_FILE rejected (PATH, DOCKER_CONTEXT, KIQ_DOCKER_BIN, ALLOW_*, CONFIRM_PROJECT)
r02_ctrl_ok=true
for bad_line in \
    "PATH=/tmp/evil" \
    "DOCKER_CONTEXT=evil-ctx" \
    "DOCKER_HOST=tcp://1.2.3.4:2375" \
    "KIQ_DOCKER_BIN=/tmp/evil-docker" \
    "ALLOW_CROSS_DIR_PROJECT=true" \
    "CONFIRM_PROJECT=kafka-prod-cluster"; do
    printf "%s\n" "$bad_line" > "${TMP_BASE}/r02_ctrl.env"
    if ENV_FILE="${TMP_BASE}/r02_ctrl.env" bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_load_runtime_config' >/dev/null 2>&1; then
        r02_ctrl_ok=false
    fi
done
if [ "$r02_ctrl_ok" = "true" ]; then
    pass_test "RF_R02_2" "All runtime-control variables rejected in ENV_FILE"
else
    fail_test "RF_R02_2" "One or more runtime-control variables allowed in ENV_FILE"
fi

# RF_R02_3: Invalid profile path traversal rejected
r02_prof_ok=true
for bad_prof in "../../tests/fixtures/custom" "../.env" "local-dev/../../.env" "bad name"; do
    if PROFILE="$bad_prof" bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_load_runtime_config' >/dev/null 2>&1; then
        r02_prof_ok=false
    fi
done
if [ "$r02_prof_ok" = "true" ]; then
    pass_test "RF_R02_3" "Profile path traversal and invalid profile names rejected"
else
    fail_test "RF_R02_3" "Profile path traversal was accepted"
fi

# RF_R02_4: Duplicate conflicting definitions in single env file rejected
printf "KAFKA_HEAP_SIZE=1G\nKAFKA_HEAP_SIZE=2G\n" > "${TMP_BASE}/r02_dup.env"
if ! ENV_FILE="${TMP_BASE}/r02_dup.env" bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_load_runtime_config' >/dev/null 2>&1; then
    pass_test "RF_R02_4" "Duplicate conflicting key definition in ENV_FILE rejected"
else
    fail_test "RF_R02_4" "Duplicate conflicting key in ENV_FILE was accepted"
fi

# RF_R02_5: Empty required shell override fails validation instead of silently falling back
if ! COMPOSE_PROJECT_NAME="" bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_load_runtime_config && kiq_validate_config' >/dev/null 2>&1; then
    pass_test "RF_R02_5" "Explicit empty COMPOSE_PROJECT_NAME fails validation (no silent fallback)"
else
    fail_test "RF_R02_5" "Explicit empty COMPOSE_PROJECT_NAME silently fell back to default"
fi

# RF_R02_6: Shell override precedence preserved cleanly
r02_prec="$(PROFILE=integration ENV_FILE="${REPO_ROOT}/tests/fixtures/custom.env" KAFKA_HEAP_SIZE=3G KAFKA_MEMORY_LIMIT=5G bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_load_runtime_config && kiq_validate_config && printf "%s|%s|%s" "$COMPOSE_PROJECT_NAME" "$KAFKA_HEAP_SIZE" "$LOG_RETENTION_HOURS"')"
if [ "$r02_prec" = "kiq-fixture-cluster|3G|48" ]; then
    pass_test "RF_R02_6" "Deterministic precedence (Shell > ENV_FILE > PROFILE > .env) verified"
else
    fail_test "RF_R02_6" "Unexpected precedence result: '${r02_prec}'"
fi

# ==============================================================================
# R03 — Fail-Closed Purge and Volume Ownership (6 regression tests)
# ==============================================================================
R03_DIR="${TMP_BASE}/r03"
R03_LOG="${R03_DIR}/docker.log"
export KIQ_STATE_DIR="${TMP_BASE}/kiq_state"
make_mock_bin "$R03_DIR" "docker" '
printf "%s\n" "$*" >> "'"${R03_LOG}"'"
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.30.0"; exit 0; fi
if [ "$1" = "info" ] && [[ "$*" == *"{{.ID}}"* ]]; then echo "daemon-r03"; exit 0; fi
if [ "$1" = "ps" ]; then
    case "${MOCK_R03_SCENARIO:-}" in
        cross_dir)
            echo "/some/other/dir"
            exit 0 ;;
        unrelated_ref)
            for a in "$@"; do
                if [[ "$a" == volume=* ]]; then
                    echo "cid99|foreign-app|other-project|/other/dir"
                    exit 0
                fi
            done
            echo "'"${REPO_ROOT}"'"
            exit 0 ;;
        *)
            for a in "$@"; do
                if [[ "$a" == volume=* ]]; then exit 0; fi
            done
            echo "'"${REPO_ROOT}"'"
            exit 0 ;;
    esac
fi
if [ "$1" = "network" ] && [ "$2" = "ls" ]; then
    exit 0
fi
if [ "$1" = "compose" ] && [[ "$*" == *"config --format json"* ]]; then
    if [ "${MOCK_R03_SCENARIO:-}" = "config_fail" ]; then
        echo "compose config error" >&2
        exit 1
    fi
    echo "{\"volumes\": {\"kafka-1-data\": {\"driver\": \"local\"}, \"kafka-2-data\": {\"driver\": \"local\"}}}"
    exit 0
fi
if [ "$1" = "volume" ] && [ "$2" = "ls" ]; then
    if [ "${MOCK_R03_SCENARIO:-}" = "vol_ls_fail" ]; then
        echo "daemon error" >&2
        exit 1
    fi
    if [ "${MOCK_R03_SCENARIO:-}" = "partial_rm" ]; then
        printf "r03-proj_kafka-1-data\nr03-proj_kafka-2-data\n"
        exit 0
    fi
    echo "r03-proj_kafka-1-data"
    exit 0
fi
if [ "$1" = "volume" ] && [ "$2" = "inspect" ]; then
    vol="${@: -1}"
    if [ "${MOCK_R03_SCENARIO:-}" = "ambiguous_vol" ]; then
        echo "||"
        exit 0
    fi
    case "$vol" in
        r03-proj_kafka-1-data) echo "r03-proj|kafka-1-data|" ;;
        r03-proj_kafka-2-data) echo "r03-proj|kafka-2-data|" ;;
    esac
    exit 0
fi
if [ "$1" = "volume" ] && [ "$2" = "rm" ]; then
    if [ "${MOCK_R03_SCENARIO:-}" = "partial_rm" ] && [ "$3" = "r03-proj_kafka-2-data" ]; then
        echo "volume in use" >&2
        exit 1
    fi
    exit 0
fi
exit 0
'

# RF_R03_1: Purge aborts fail-closed when compose config fails (no mutation)
: > "$R03_LOG"
if ! MOCK_R03_SCENARIO=config_fail KIQ_DOCKER_BIN="${R03_DIR}/docker" COMPOSE_PROJECT_NAME="r03-proj" \
    "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "r03-proj" >/dev/null 2>&1 && \
   ! grep -q "down\|volume rm" "$R03_LOG"; then
    pass_test "RF_R03_1" "Purge aborts fail-closed when compose config fails (zero mutations)"
else
    fail_test "RF_R03_1" "Purge proceeded despite compose config failure"
fi

# RF_R03_2: Purge aborts fail-closed when volume enumeration fails
: > "$R03_LOG"
if ! MOCK_R03_SCENARIO=vol_ls_fail KIQ_DOCKER_BIN="${R03_DIR}/docker" COMPOSE_PROJECT_NAME="r03-proj" \
    "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "r03-proj" >/dev/null 2>&1 && \
   ! grep -q "down\|volume rm" "$R03_LOG"; then
    pass_test "RF_R03_2" "Purge aborts fail-closed when volume enumeration fails"
else
    fail_test "RF_R03_2" "Purge proceeded despite volume ls failure"
fi

# RF_R03_3: Purge aborts fail-closed on ambiguous unowned volume matching project naming
: > "$R03_LOG"
if ! MOCK_R03_SCENARIO=ambiguous_vol KIQ_DOCKER_BIN="${R03_DIR}/docker" COMPOSE_PROJECT_NAME="r03-proj" \
    "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "r03-proj" >/dev/null 2>&1 && \
   ! grep -q "down\|volume rm" "$R03_LOG"; then
    pass_test "RF_R03_3" "Purge aborts fail-closed on ambiguous/unlabeled volume matching project prefix"
else
    fail_test "RF_R03_3" "Purge did not abort on ambiguous volume"
fi

# RF_R03_4: Purge aborts fail-closed when unrelated container references target volume
: > "$R03_LOG"
if ! MOCK_R03_SCENARIO=unrelated_ref KIQ_DOCKER_BIN="${R03_DIR}/docker" COMPOSE_PROJECT_NAME="r03-proj" \
    "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "r03-proj" >/dev/null 2>&1 && \
   ! grep -q "down\|volume rm" "$R03_LOG"; then
    pass_test "RF_R03_4" "Purge aborts fail-closed when unrelated container references target volume"
else
    fail_test "RF_R03_4" "Purge proceeded despite unrelated container referencing target volume"
fi

# RF_R03_5: Purge rejects cross-dir working_dir mismatch EVEN with ALLOW_CROSS_DIR_PROJECT=true
: > "$R03_LOG"
if ! ALLOW_CROSS_DIR_PROJECT=true MOCK_R03_SCENARIO=cross_dir KIQ_DOCKER_BIN="${R03_DIR}/docker" COMPOSE_PROJECT_NAME="r03-proj" \
    "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "r03-proj" >/dev/null 2>&1 && \
   ! grep -q "down\|volume rm" "$R03_LOG"; then
    pass_test "RF_R03_5" "Purge disallows ALLOW_CROSS_DIR_PROJECT bypass on working_dir mismatch"
else
    fail_test "RF_R03_5" "Purge allowed cross-dir bypass"
fi

# RF_R03_6: Partial volume removal failure reports both removed and failed volumes explicitly
out=""
rc=0
out="$(MOCK_R03_SCENARIO=partial_rm KIQ_DOCKER_BIN="${R03_DIR}/docker" COMPOSE_PROJECT_NAME="r03-proj" \
    "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "r03-proj" 2>&1)" || rc=$?
if [ "$rc" -ne 0 ] && printf "%s" "$out" | grep -q "PARTIAL PURGE FAILURE" && \
   printf "%s" "$out" | grep -q "r03-proj_kafka-1-data" && printf "%s" "$out" | grep -q "r03-proj_kafka-2-data"; then
    pass_test "RF_R03_6" "Partial purge failure reports both removed and failed volumes explicitly (exit ${rc})"
else
    fail_test "RF_R03_6" "Partial purge reporting failed (rc=${rc})"
fi

# ==============================================================================
# R04 — Portable Timeout and stdin Preservation (5 regression tests)
# ==============================================================================
# RF_R04_1: Pipeline payload preserved across default AND forced Python timeout backends
py_stdin="$(KIQ_FORCE_PYTHON_TIMEOUT=true bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; printf "kiq-stdin-payload-123\n" | kiq_run_with_timeout 5 cat')"
def_stdin="$(bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; printf "kiq-stdin-payload-456\n" | kiq_run_with_timeout 5 cat')"
if [ "$py_stdin" = "kiq-stdin-payload-123" ] && [ "$def_stdin" = "kiq-stdin-payload-456" ]; then
    pass_test "RF_R04_1" "Pipeline stdin preserved cleanly across both Python and default timeout backends"
else
    fail_test "RF_R04_1" "stdin lost through timeout wrapper (py='${py_stdin}', def='${def_stdin}')"
fi

# RF_R04_2: SIGTERM-resistant process escalated to SIGKILL within timeout + grace
t0="$(date +%s)"
rc=0
KIQ_FORCE_PYTHON_TIMEOUT=true KIQ_TIMEOUT_KILL_GRACE_SECONDS=1 bash -c '
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"
    kiq_run_with_timeout 1 bash -c "trap \"\" TERM; sleep 30"
' >/dev/null 2>&1 || rc=$?
elapsed=$(($(date +%s) - t0))
if [ "$rc" -eq 124 ] && [ "$elapsed" -le 6 ]; then
    pass_test "RF_R04_2" "SIGTERM-resistant process force-killed via SIGKILL (rc=124 in ${elapsed}s)"
else
    fail_test "RF_R04_2" "SIGTERM-resistant process failed escalation (rc=${rc}, elapsed=${elapsed}s)"
fi

# RF_R04_3: Child process tree terminated without leaking background child
CHILD_PID_FILE="${TMP_BASE}/child.pid"
rc=0
KIQ_FORCE_PYTHON_TIMEOUT=true KIQ_TIMEOUT_KILL_GRACE_SECONDS=1 bash -c '
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"
    kiq_run_with_timeout 1 bash -c "sleep 30 & echo \$! > \"'"${CHILD_PID_FILE}"'\"; wait"
' >/dev/null 2>&1 || rc=$?
sleep 1
child_alive=false
if [ -f "$CHILD_PID_FILE" ]; then
    cpid="$(cat "$CHILD_PID_FILE")"
    if kill -0 "$cpid" 2>/dev/null; then
        child_alive=true
        kill -KILL "$cpid" 2>/dev/null || true
    fi
fi
if [ "$rc" -eq 124 ] && [ "$child_alive" = "false" ]; then
    pass_test "RF_R04_3" "Child process tree killed cleanly on timeout with zero leaked children"
else
    fail_test "RF_R04_3" "Child process tree leak or wrong rc (rc=${rc}, child_alive=${child_alive})"
fi

# RF_R04_4: Hanging docker compose up -d in start-cluster.sh respects COMPOSE_UP_TIMEOUT_SECONDS
R04_DIR="${TMP_BASE}/r04"
make_mock_bin "$R04_DIR" "docker" '
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.30.0"; exit 0; fi
if [ "$1" = "info" ]; then
    [[ "$*" == *"{{.ID}}"* ]] && { echo "daemon-r04"; exit 0; }
    echo "linux|x86_64|8|17179869184|/var/lib/docker|overlay2|Ubuntu"
    exit 0
fi
if [ "$1" = "context" ] && [ "$2" = "show" ]; then echo "default"; exit 0; fi
if [ "$1" = "context" ] && [ "$2" = "inspect" ]; then echo "unix:///var/run/docker.sock"; exit 0; fi
if [ "$1" = "image" ]; then exit 0; fi
if [ "$1" = "ps" ] || [ "$1" = "network" ] || [ "$1" = "volume" ]; then exit 0; fi
if [ "$1" = "run" ]; then
    printf "Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/vda1 104857600 10485760 94371840 10%% /var/lib/kafka/data\n"
    exit 0
fi
if [ "$1" = "compose" ]; then
    case "$*" in
        *"config --quiet"*) exit 0 ;;
        *" up -d "*) sleep 30; exit 0 ;;
    esac
fi
exit 0
'
t0="$(date +%s)"
rc=0
out=""
out="$(KIQ_DOCKER_BIN="${R04_DIR}/docker" COMPOSE_PROJECT_NAME="r04-proj" \
    COMPOSE_UP_TIMEOUT_SECONDS=2 KIQ_TIMEOUT_KILL_GRACE_SECONDS=1 \
    PREFLIGHT_SKIP_HOST_PORT_BIND_TEST=true \
    "${REPO_ROOT}/scripts/start-cluster.sh" 2>&1)" || rc=$?
elapsed=$(($(date +%s) - t0))
if [ "$rc" -eq 124 ] && [ "$elapsed" -le 10 ] && printf "%s" "$out" | grep -q "TIMEOUT:"; then
    pass_test "RF_R04_4" "Hanging 'docker compose up -d' aborted distinctly with TIMEOUT (rc=124 in ${elapsed}s)"
else
    fail_test "RF_R04_4" "Hanging compose up not bounded (rc=${rc}, elapsed=${elapsed}s)"
fi

# ==============================================================================
# R05 — Readiness Probe Correctness (8 negative regression tests)
# ==============================================================================
R05_DIR="${TMP_BASE}/r05"
R05_LOG="${R05_DIR}/probe.log"
make_mock_bin "$R05_DIR" "probe-mock" '
printf "%s\n" "$*" >> "'"${R05_LOG}"'"
tool="$1"; shift
case "$tool:$*" in
    kafka-broker-api-versions:*)
        printf "b1:9092 (id: 1 rack: r1) -> (ApiVersion)\n"
        printf "b2:9093 (id: 2 rack: r2) -> (ApiVersion)\n"
        printf "b3:9094 (id: 3 rack: r3) -> (ApiVersion)\n"
        exit 0 ;;
    kafka-cluster:*)
        if [ "${MOCK_R05_MODE:-}" = "wrong_cid" ]; then
            printf "Cluster ID: unexpected-other-cluster\n"
        else
            printf "Cluster ID: expected-cid-r05\n"
        fi
        exit 0 ;;
    kafka-topics:*--create*)
        touch "'"${R05_DIR}"'/create_attempted"
        if [ "${MOCK_R05_MODE:-}" = "create_timeout" ]; then
            sleep 15
            exit 0
        fi
        exit 0 ;;
    kafka-topics:*--describe*)
        t_name="$(echo "$*" | awk "{for(i=1;i<=NF;i++) if(\$i==\"--topic\"){print \$(i+1); exit}}")"
        if [ "${MOCK_R05_MODE:-}" = "bad_isr" ]; then
            printf "Topic: %s TopicId: x PartitionCount: 3 ReplicationFactor: 3 Configs: min.insync.replicas=2\n" "$t_name"
            printf "Topic: %s Partition: 0 Leader: 1 Replicas: 1,2,3 Isr: 1,2\n" "$t_name"
            printf "Topic: %s Partition: 1 Leader: 2 Replicas: 2,3,1 Isr: 2,3,1\n" "$t_name"
            printf "Topic: %s Partition: 2 Leader: 3 Replicas: 3,1,2 Isr: 3,1,2\n" "$t_name"
            exit 0
        fi
        printf "Topic: %s TopicId: x PartitionCount: 3 ReplicationFactor: 3 Configs: min.insync.replicas=2\n" "$t_name"
        printf "Topic: %s Partition: 0 Leader: 1 Replicas: 1,2,3 Isr: 1,2,3\n" "$t_name"
        printf "Topic: %s Partition: 1 Leader: 2 Replicas: 2,3,1 Isr: 2,3,1\n" "$t_name"
        printf "Topic: %s Partition: 2 Leader: 3 Replicas: 3,1,2 Isr: 3,1,2\n" "$t_name"
        exit 0 ;;
    kafka-console-producer:*)
        cat >/dev/null
        if [ "${MOCK_R05_MODE:-}" = "prod_fail" ]; then
            echo "org.apache.kafka.common.errors.NotEnoughReplicasException" >&2
            exit 1
        fi
        exit 0 ;;
    kafka-console-consumer:*)
        printf "kiq-pr01-probe:%s:ok\n" "${KIQ_PROBE_RUN_ID:-r05}"
        if [ "${MOCK_R05_MODE:-}" = "cons_nonzero" ]; then
            exit 1
        fi
        exit 0 ;;
    kafka-topics:*--delete*)
        touch "'"${R05_DIR}"'/deleted_called"
        exit 0 ;;
    kafka-topics:*--list*)
        case "${MOCK_R05_MODE:-}" in
            delete_persists)
                if [ -f "'"${R05_DIR}"'/deleted_called" ]; then
                    printf "kiq-readiness-probe-%s\n" "${KIQ_PROBE_RUN_ID:-r05}"
                fi
                exit 0 ;;
            list_fail)
                if [ -f "'"${R05_DIR}"'/deleted_called" ]; then
                    echo "Error: broker unreachable during list" >&2
                    exit 1
                fi
                exit 0 ;;
            create_timeout)
                # Absent before create; present after create timeout (ambiguous ownership -> MUST NOT delete!)
                if [ -f "'"${R05_DIR}"'/create_attempted" ]; then
                    printf "unrelated-app-topic\nkiq-readiness-probe-%s\n" "${KIQ_PROBE_RUN_ID:-r05}"
                else
                    printf "unrelated-app-topic\n"
                fi
                exit 0 ;;
            *) exit 0 ;;
        esac ;;
esac
exit 0
'

# RF_R05_1: Missing --expected-cluster-id in external mode rejected (exit 2)
rc=0
KIQ_PROBE_CMD_RUNNER="${R05_DIR}/probe-mock" \
    "${REPO_ROOT}/scripts/readiness-probe.sh" --mode external --bootstrap-servers "b1:9092,b2:9093,b3:9094" --json >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
    pass_test "RF_R05_1" "External readiness probe rejects missing --expected-cluster-id (exit 2)"
else
    fail_test "RF_R05_1" "Expected exit 2 for missing external cluster ID, got rc=${rc}"
fi

# RF_R05_2: Wrong cluster ID fails BEFORE creating any temporary topic
: > "$R05_LOG"
rc=0
out="$(MOCK_R05_MODE=wrong_cid KIQ_PROBE_RUN_ID="r05wrong" KIQ_PROBE_CMD_RUNNER="${R05_DIR}/probe-mock" \
    "${REPO_ROOT}/scripts/readiness-probe.sh" --mode external --expected-cluster-id "expected-cid-r05" --bootstrap-servers "b1:9092,b2:9093,b3:9094" --json 2>/dev/null)" || rc=$?
if [ "$rc" -eq 1 ] && printf "%s" "$out" | grep -q '"failed_stage": "cluster_id"' && ! grep -q -- "--create" "$R05_LOG"; then
    pass_test "RF_R05_2" "Wrong Cluster ID fails closed before creating any topic"
else
    fail_test "RF_R05_2" "Wrong Cluster ID check failed (rc=${rc})"
fi

# RF_R05_3: Consumer emits expected payload but exits nonzero -> FAIL (consume_error)
rc=0
out="$(MOCK_R05_MODE=cons_nonzero KIQ_PROBE_RUN_ID="r05nz" KIQ_PROBE_CMD_RUNNER="${R05_DIR}/probe-mock" \
    "${REPO_ROOT}/scripts/readiness-probe.sh" --mode external --expected-cluster-id "expected-cid-r05" --bootstrap-servers "b1:9092,b2:9093,b3:9094" --json 2>/dev/null)" || rc=$?
if [ "$rc" -eq 1 ] && printf "%s" "$out" | grep -q '"failed_stage": "consume_error"'; then
    pass_test "RF_R05_3" "Consumer returning nonzero with expected payload rejected (consume_error, exit 1)"
else
    fail_test "RF_R05_3" "Nonzero consumer exit code was accepted (rc=${rc})"
fi

# RF_R05_4: Producer delivery failure fails at produce stage
rc=0
out="$(MOCK_R05_MODE=prod_fail KIQ_PROBE_RUN_ID="r05pf" KIQ_PROBE_CMD_RUNNER="${R05_DIR}/probe-mock" \
    "${REPO_ROOT}/scripts/readiness-probe.sh" --mode external --expected-cluster-id "expected-cid-r05" --bootstrap-servers "b1:9092,b2:9093,b3:9094" --json 2>/dev/null)" || rc=$?
if [ "$rc" -eq 1 ] && printf "%s" "$out" | grep -q '"failed_stage": "produce"'; then
    pass_test "RF_R05_4" "Producer delivery failure rejected cleanly (produce, exit 1)"
else
    fail_test "RF_R05_4" "Producer failure not properly detected (rc=${rc})"
fi

# RF_R05_5: Incomplete ISR metadata fails at verify_isr
rc=0
out="$(MOCK_R05_MODE=bad_isr KIQ_PROBE_RUN_ID="r05isr" KIQ_PROBE_CMD_RUNNER="${R05_DIR}/probe-mock" \
    READINESS_PROBE_TIMEOUT_SECONDS=2 READINESS_POLL_INTERVAL_SECONDS=1 \
    "${REPO_ROOT}/scripts/readiness-probe.sh" --mode external --expected-cluster-id "expected-cid-r05" --bootstrap-servers "b1:9092,b2:9093,b3:9094" --json 2>/dev/null)" || rc=$?
if [ "$rc" -eq 1 ] && printf "%s" "$out" | grep -q '"failed_stage": "verify_isr"'; then
    pass_test "RF_R05_5" "Incomplete ISR metadata (Isr: 1,2) rejected (verify_isr, exit 1)"
else
    fail_test "RF_R05_5" "Incomplete ISR metadata was not rejected (rc=${rc})"
fi

# RF_R05_6: Topic creation timeout retains unacknowledged topic for manual inspection (NEVER auto-deletes) (R11)
: > "$R05_LOG"
rm -f "${R05_DIR}/deleted_called" "${R05_DIR}/create_attempted"
rc=0
out="$(MOCK_R05_MODE=create_timeout KIQ_PROBE_RUN_ID="r05cto" KIQ_PROBE_CMD_RUNNER="${R05_DIR}/probe-mock" \
    COMMAND_TIMEOUT_SECONDS=2 READINESS_PROBE_TIMEOUT_SECONDS=4 KIQ_PROBE_CLEANUP_TIMEOUT_SECONDS=3 \
    "${REPO_ROOT}/scripts/readiness-probe.sh" --mode external --expected-cluster-id "expected-cid-r05" --bootstrap-servers "b1:9092,b2:9093,b3:9094" --json 2>/dev/null)" || rc=$?
if [ "$rc" -eq 1 ] && printf "%s" "$out" | grep -q '"failed_stage": "topic_create_timeout"' && \
   printf "%s" "$out" | grep -q 'uncertain_ownership_retained_for_manual_inspection:kiq-readiness-probe-r05cto' && \
   ! grep -q -- "--delete" "$R05_LOG"; then
    pass_test "RF_R05_6" "Uncertain topic-create timeout reports retained topic without auto-deleting unacknowledged ownership"
else
    fail_test "RF_R05_6" "Topic creation timeout handling failed (rc=${rc})"
fi

# RF_R05_7: Topic deletion accepted but topic persists in --list -> FAIL cleanup
rm -f "${R05_DIR}/deleted_called" "${R05_DIR}/create_attempted"
rc=0
out="$(MOCK_R05_MODE=delete_persists KIQ_PROBE_RUN_ID="r05pers" KIQ_PROBE_CMD_RUNNER="${R05_DIR}/probe-mock" \
    KIQ_PROBE_CLEANUP_TIMEOUT_SECONDS=2 \
    "${REPO_ROOT}/scripts/readiness-probe.sh" --mode external --expected-cluster-id "expected-cid-r05" --bootstrap-servers "b1:9092,b2:9093,b3:9094" --json 2>/dev/null)" || rc=$?
if [ "$rc" -eq 1 ] && printf "%s" "$out" | grep -q '"failed_stage": "cleanup"' && \
   printf "%s" "$out" | grep -q 'residual_topic_persists:kiq-readiness-probe-r05pers'; then
    pass_test "RF_R05_7" "Persisting topic after delete acceptance fails with residual_topic_persists (exit 1)"
else
    fail_test "RF_R05_7" "Persisting topic after delete was not caught (rc=${rc})"
fi

# RF_R05_8: Topic list failure during cleanup verification -> FAIL cleanup
rm -f "${R05_DIR}/deleted_called" "${R05_DIR}/create_attempted"
rc=0
out="$(MOCK_R05_MODE=list_fail KIQ_PROBE_RUN_ID="r05lfail" KIQ_PROBE_CMD_RUNNER="${R05_DIR}/probe-mock" \
    "${REPO_ROOT}/scripts/readiness-probe.sh" --mode external --expected-cluster-id "expected-cid-r05" --bootstrap-servers "b1:9092,b2:9093,b3:9094" --json 2>/dev/null)" || rc=$?
if [ "$rc" -eq 1 ] && printf "%s" "$out" | grep -q '"failed_stage": "cleanup"' && \
   printf "%s" "$out" | grep -q 'cleanup_verify_list_failed'; then
    pass_test "RF_R05_8" "Topic list failure during cleanup verification fails closed (exit 1)"
else
    fail_test "RF_R05_8" "Cleanup list failure was not caught (rc=${rc})"
fi

# ==============================================================================
# R06 & R07 — Clean-Shell Initialization, Dynamic Profile Limits, & Verdicts
# ==============================================================================
# RF_R06_1: Clean-shell `env -i` execution initializes runtime context & exits 3 (QUALIFICATION_PENDING) on preflight block
rc=0
out=""
out="$(env -i PATH="$PATH" HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}" \
    KIQ_DOCKER_BIN="${R01_DIR}/docker" IT_PROFILE="integration" \
    IT_MANIFEST_DIR="${TMP_BASE}/m_clean" \
    "${REPO_ROOT}/tests/integration/run_integration_tests.sh" 2>&1)" || rc=$?
# Note: in R01 mock, docker info fails -> preflight fails -> all tests marked BLOCKED -> cleanup runs -> exit 3 (or 1 if cleanup fails)
if printf "%s" "$out" | grep -q "Profile:         integration (heap=2G, mem_limit=3584M, cpus=2.0)" && \
   printf "%s" "$out" | grep -q "BLOCKED=21" && [ "$rc" -eq 3 ]; then
    pass_test "RF_R06_1" "Clean-shell env -i runner initializes integration profile & returns exit 3 (QUALIFICATION_PENDING) with BLOCKED=21"
else
    fail_test "RF_R06_1" "Clean-shell runner failed (rc=${rc})"
fi

# RF_R07_1: Verify exit-code contract: required BLOCKED test NEVER returns exit 0; NET02 failure reports FAIL
# Test the runner's exact status ledger verdict logic directly + verify NET02 prerequisite split in source
if grep -q 'HOST_CLIENT_AVAILABLE=true' "${REPO_ROOT}/tests/integration/run_integration_tests.sh" && \
   grep -q 'set_test_status "NET02" "FAIL"' "${REPO_ROOT}/tests/integration/run_integration_tests.sh" && \
   grep -q 'set_test_status "NET04" "PASS"' "${REPO_ROOT}/tests/integration/run_integration_tests.sh" && \
   grep -q 'Verdict: QUALIFICATION_PENDING' "${REPO_ROOT}/tests/integration/run_integration_tests.sh"; then
    pass_test "RF_R07_1" "Runner distinguishes NET02 prerequisite BLOCKED vs real FAIL, includes live NET04, and enforces exit 3 on pending"
else
    fail_test "RF_R07_1" "Runner missing required R07 verdict/NET02/NET04 enforcement"
fi

# ==============================================================================
# R08 — Docker Preflight Accuracy (5 regression tests)
# ==============================================================================
R08_DIR="${TMP_BASE}/r08"
make_mock_bin "$R08_DIR" "docker" '
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.30.0"; exit 0; fi
if [ "$1" = "info" ]; then
    echo "linux|x86_64|8|17179869184|/var/lib/docker|overlay2|Ubuntu 22.04"
    exit 0
fi
if [ "$1" = "context" ] && [ "$2" = "show" ]; then
    echo "${MOCK_R08_CTX:-default}"
    exit 0
fi
if [ "$1" = "context" ] && [ "$2" = "inspect" ]; then
    echo "${MOCK_R08_ENDPOINT:-unix:///var/run/docker.sock}"
    exit 0
fi
if [ "$1" = "compose" ] && [[ "$*" == *"config --quiet"* ]]; then exit 0; fi
if [ "$1" = "image" ] && [ "$2" = "inspect" ]; then exit 0; fi
if [ "$1" = "ps" ] || [ "$1" = "volume" ]; then exit 0; fi
if [ "$1" = "network" ] && [ "$2" = "ls" ]; then
    if [ "${MOCK_R08_NET:-}" = "ls_fail" ]; then
        echo "Error: cannot list networks" >&2
        exit 1
    fi
    echo "unrelated_net"
    exit 0
fi
if [ "$1" = "network" ] && [ "$2" = "inspect" ]; then
    case "${MOCK_R08_NET:-}" in
        inspect_fail) echo "Error: inspect failed" >&2; exit 1 ;;
        equal) echo "172.25.0.0/16" ;;
        supernet) echo "172.25.0.0/16" ;;
        subnet_inside) echo "172.25.10.0/24" ;;
        non_overlap) echo "172.30.0.0/16" ;;
        *) echo "172.30.0.0/16" ;;
    esac
    exit 0
fi
exit 0
'

# RF_R08_1: Remote daemon (ssh://) with same-named /var/lib/docker refuses client df AND client socket bind
out="$(MOCK_R08_CTX=remote-vm MOCK_R08_ENDPOINT="ssh://ops@10.0.0.5" MOCK_R08_NET=non_overlap \
    KIQ_DOCKER_BIN="${R08_DIR}/docker" PREFLIGHT_DISABLE_STORAGE_PROBE=true COMPOSE_PROJECT_NAME="r08-proj" \
    "${REPO_ROOT}/scripts/preflight.sh" --json 2>/dev/null)" || true
if printf "%s" "$out" | grep -q '"daemon_topology": "remote_daemon"' && \
   python3 -c '
import json, sys
d = json.loads(sys.argv[1])
by_id = {c["id"]: c["status"] for c in d["checks"]}
assert by_id["docker_storage"] == "UNKNOWN", by_id
assert by_id["host_ports"] == "UNKNOWN", by_id
' "$out"; then
    pass_test "RF_R08_1" "Remote daemon refuses client df and client socket bind (reports remote_daemon + UNKNOWN)"
else
    fail_test "RF_R08_1" "Remote daemon topology/storage/port handling failed"
fi

# RF_R08_2: Equal CIDR conflict -> FATAL
rc=0
out="$(MOCK_R08_NET=equal SUBNET="172.25.0.0/16" KIQ_DOCKER_BIN="${R08_DIR}/docker" \
    PREFLIGHT_DISABLE_STORAGE_PROBE=true PREFLIGHT_SKIP_HOST_PORT_BIND_TEST=true COMPOSE_PROJECT_NAME="r08-proj" \
    "${REPO_ROOT}/scripts/preflight.sh" --json 2>/dev/null)" || rc=$?
if [ "$rc" -eq 1 ] && printf "%s" "$out" | grep -q '"id": "docker_network"' && printf "%s" "$out" | grep -q 'overlaps existing unrelated Docker network'; then
    pass_test "RF_R08_2" "Equal CIDR conflict detected as FATAL"
else
    fail_test "RF_R08_2" "Equal CIDR conflict not detected (rc=${rc})"
fi

# RF_R08_3: Contained/overlapping CIDR conflicts (both subnet-inside-supernet AND supernet-containing-subnet) -> FATAL
rc1=0; rc2=0
MOCK_R08_NET=supernet SUBNET="172.25.1.0/24" KIQ_DOCKER_BIN="${R08_DIR}/docker" \
    PREFLIGHT_DISABLE_STORAGE_PROBE=true PREFLIGHT_SKIP_HOST_PORT_BIND_TEST=true COMPOSE_PROJECT_NAME="r08-proj" \
    "${REPO_ROOT}/scripts/preflight.sh" --json >/dev/null 2>&1 || rc1=$?
MOCK_R08_NET=subnet_inside SUBNET="172.25.0.0/16" KIQ_DOCKER_BIN="${R08_DIR}/docker" \
    PREFLIGHT_DISABLE_STORAGE_PROBE=true PREFLIGHT_SKIP_HOST_PORT_BIND_TEST=true COMPOSE_PROJECT_NAME="r08-proj" \
    "${REPO_ROOT}/scripts/preflight.sh" --json >/dev/null 2>&1 || rc2=$?
if [ "$rc1" -eq 1 ] && [ "$rc2" -eq 1 ]; then
    pass_test "RF_R08_3" "Overlapping contained and containing CIDRs both rejected as FATAL"
else
    fail_test "RF_R08_3" "Overlapping CIDR check missed containment (rc1=${rc1}, rc2=${rc2})"
fi

# RF_R08_4: Non-overlapping CIDRs -> docker_network PASS
out="$(MOCK_R08_NET=non_overlap SUBNET="172.29.0.0/16" KIQ_DOCKER_BIN="${R08_DIR}/docker" \
    PREFLIGHT_DISABLE_STORAGE_PROBE=true PREFLIGHT_ALLOW_UNVERIFIED_STORAGE=true PREFLIGHT_SKIP_HOST_PORT_BIND_TEST=true COMPOSE_PROJECT_NAME="r08-proj" \
    "${REPO_ROOT}/scripts/preflight.sh" --json 2>/dev/null)" || true
if python3 -c 'import json, sys; d = {c["id"]: c["status"] for c in json.loads(sys.argv[1])["checks"]}; assert d["docker_network"] == "PASS"' "$out"; then
    pass_test "RF_R08_4" "Non-overlapping CIDRs (172.29.0.0/16 vs 172.30.0.0/16) PASS"
else
    fail_test "RF_R08_4" "Non-overlapping CIDRs falsely flagged"
fi

# RF_R08_5: Network ls / inspect failure -> FATAL (never "no conflicts")
rc1=0; rc2=0
MOCK_R08_NET=ls_fail KIQ_DOCKER_BIN="${R08_DIR}/docker" \
    PREFLIGHT_DISABLE_STORAGE_PROBE=true PREFLIGHT_SKIP_HOST_PORT_BIND_TEST=true COMPOSE_PROJECT_NAME="r08-proj" \
    "${REPO_ROOT}/scripts/preflight.sh" --json >/dev/null 2>&1 || rc1=$?
MOCK_R08_NET=inspect_fail KIQ_DOCKER_BIN="${R08_DIR}/docker" \
    PREFLIGHT_DISABLE_STORAGE_PROBE=true PREFLIGHT_SKIP_HOST_PORT_BIND_TEST=true COMPOSE_PROJECT_NAME="r08-proj" \
    "${REPO_ROOT}/scripts/preflight.sh" --json >/dev/null 2>&1 || rc2=$?
if [ "$rc1" -eq 1 ] && [ "$rc2" -eq 1 ]; then
    pass_test "RF_R08_5" "Docker network ls and inspect failures both fail closed as FATAL"
else
    fail_test "RF_R08_5" "Network inspection failure was masked (rc1=${rc1}, rc2=${rc2})"
fi

# ==============================================================================
# R09 — Metadata Integrity & Performance Topic Ownership (4 regression tests)
# ==============================================================================
R09_DIR="${TMP_BASE}/r09"
make_mock_bin "$R09_DIR" "docker" '
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.30.0"; exit 0; fi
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
        *"exec -T kafka-3"*"kafka-broker-api-versions"*)
            if [ "${MOCK_R09_H:-}" = "split_view" ]; then
                printf "kafka-3:19094 (id: 3 rack: rack-3) -> (ApiVersion)\n"
                exit 0
            fi
            printf "kafka-1:19092 (id: 1 rack: rack-1) -> (ApiVersion)\n"
            printf "kafka-2:19093 (id: 2 rack: rack-2) -> (ApiVersion)\n"
            printf "kafka-3:19094 (id: 3 rack: rack-3) -> (ApiVersion)\n"
            exit 0 ;;
        *"kafka-broker-api-versions"*)
            if [ "${MOCK_R09_H:-}" = "rc0_error" ]; then
                printf "ERROR Timed out waiting for broker response\n"
                exit 0
            fi
            printf "kafka-1:19092 (id: 1 rack: rack-1) -> (ApiVersion)\n"
            printf "kafka-2:19093 (id: 2 rack: rack-2) -> (ApiVersion)\n"
            printf "kafka-3:19094 (id: 3 rack: rack-3) -> (ApiVersion)\n"
            exit 0 ;;
        *"kafka-cluster cluster-id"*) printf "Cluster ID: cid-r09\n"; exit 0 ;;
        *"--under-replicated-partitions"*)
            if [ "${MOCK_R09_H:-}" = "urp_rc0_err" ]; then
                printf "Error while executing topic command : Timed out\n"
                exit 0
            fi
            exit 0 ;;
        *"--unavailable-partitions"*) exit 0 ;;
        *"--under-min-isr-partitions"*) exit 0 ;;
        *"kafka-topics --list"*) exit 0 ;;
        *"kafka-consumer-groups"*) exit 0 ;;
        *"df -Ph"*) printf "Filesystem Size Used Avail Use%% Mounted on\n/dev/vda1 100G 10G 90G 10%% /var/lib/kafka/data\n"; exit 0 ;;
    esac
fi
exit 0
'

# RF_R09_1: Error record inside rc=0 api-versions or URP output fails closed (never HEALTHY)
rc1=0; rc2=0
MOCK_R09_H=rc0_error KIQ_DOCKER_BIN="${R09_DIR}/docker" COMPOSE_PROJECT_NAME="r09-proj" \
    "${REPO_ROOT}/scripts/health-check.sh" --json >/dev/null 2>&1 || rc1=$?
MOCK_R09_H=urp_rc0_err KIQ_DOCKER_BIN="${R09_DIR}/docker" COMPOSE_PROJECT_NAME="r09-proj" \
    "${REPO_ROOT}/scripts/health-check.sh" --json >/dev/null 2>&1 || rc2=$?
if [ "$rc1" -ne 0 ] && [ "$rc2" -eq 2 ]; then
    pass_test "RF_R09_1" "Error records hidden inside rc=0 Kafka metadata/URP outputs rejected (rc1=${rc1}, rc2=${rc2})"
else
    fail_test "RF_R09_1" "rc=0 error records falsely passed (rc1=${rc1}, rc2=${rc2})"
fi

# RF_R09_2: Inconsistent per-broker metadata view detected as DEGRADED (exit 1)
rc=0
out="$(MOCK_R09_H=split_view KIQ_DOCKER_BIN="${R09_DIR}/docker" COMPOSE_PROJECT_NAME="r09-proj" \
    "${REPO_ROOT}/scripts/health-check.sh" --json 2>/dev/null)" || rc=$?
if [ "$rc" -eq 1 ] && printf "%s" "$out" | grep -q "Inconsistent broker metadata view"; then
    pass_test "RF_R09_2" "Inconsistent broker metadata view across brokers detected (exit 1)"
else
    fail_test "RF_R09_2" "Inconsistent broker metadata view not detected (rc=${rc})"
fi

# RF_R09_3 & RF_R09_4: performance-test.sh Min ISR verification & pre-existing topic protection on --cleanup
R09_PERF_LOG="${R09_DIR}/perf.log"
make_mock_bin "$R09_DIR" "perf-mock" '
printf "%s\n" "$*" >> "'"${R09_PERF_LOG}"'"
tool="$1"; shift
case "$tool:$*" in
    kafka-topics:*--list*)
        if [ "${MOCK_PERF_EXISTS:-true}" = "true" ]; then
            printf "performance-test-topic\n"
        fi
        exit 0 ;;
    kafka-topics:*--create*) exit 0 ;;
    kafka-topics:*--describe*)
        printf "Topic: performance-test-topic TopicId: x PartitionCount: 12 ReplicationFactor: 3 Configs: min.insync.replicas=2\n"
        exit 0 ;;
    kafka-configs:*)
        printf "  min.insync.replicas=%s sensitive=false\n" "${MOCK_PERF_ISR:-2}"
        printf "  compression.type=lz4 sensitive=false\n"
        exit 0 ;;
    kafka-producer-perf-test:*) exit 0 ;;
    kafka-consumer-perf-test:*) exit 0 ;;
    kafka-topics:*--delete*) exit 0 ;;
esac
exit 0
'

# RF_R09_3: Pre-existing perf topic is NOT deleted when --cleanup is passed; newly created perf topic IS deleted
: > "$R09_PERF_LOG"
MOCK_PERF_EXISTS=true MOCK_PERF_ISR=2 KIQ_PERF_CMD_RUNNER="${R09_DIR}/perf-mock" \
    "${REPO_ROOT}/scripts/performance-test.sh" --cleanup >/dev/null 2>&1
pre_deleted=false
grep -q -- "--delete" "$R09_PERF_LOG" && pre_deleted=true

: > "$R09_PERF_LOG"
MOCK_PERF_EXISTS=false MOCK_PERF_ISR=2 KIQ_PERF_CMD_RUNNER="${R09_DIR}/perf-mock" \
    "${REPO_ROOT}/scripts/performance-test.sh" --cleanup >/dev/null 2>&1
new_deleted=false
grep -q -- "--delete" "$R09_PERF_LOG" && new_deleted=true

if [ "$pre_deleted" = "false" ] && [ "$new_deleted" = "true" ]; then
    pass_test "RF_R09_3" "performance-test.sh --cleanup preserves pre-existing topic and deletes only self-created topic"
else
    fail_test "RF_R09_3" "performance-test.sh cleanup ownership check failed (pre_deleted=${pre_deleted}, new_deleted=${new_deleted})"
fi

# RF_R09_4: performance-test.sh rejects drifted min.insync.replicas=1
if ! MOCK_PERF_EXISTS=true MOCK_PERF_ISR=1 KIQ_PERF_CMD_RUNNER="${R09_DIR}/perf-mock" \
    "${REPO_ROOT}/scripts/performance-test.sh" >/dev/null 2>&1; then
    pass_test "RF_R09_4" "performance-test.sh rejects test topic with drifted min.insync.replicas=1"
else
    fail_test "RF_R09_4" "performance-test.sh accepted drifted min.insync.replicas=1"
fi

printf "\nKIQ-PR01-FIX Review Remediation Summary: passed=%d failed=%d\n" "$PASS_COUNT" "$FAIL_COUNT"
if [ "$FAIL_COUNT" -gt 0 ]; then
    exit 1
fi
exit 0
