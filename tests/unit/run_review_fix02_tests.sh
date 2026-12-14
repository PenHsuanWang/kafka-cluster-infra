#!/usr/bin/env bash
# ==============================================================================
# KIQ-PR01-FIX02 — Second-Round Independent Review Remediation Suite (R10-R15)
#
# Executable regression tests exercising real failure paths (not source greps)
# for every mandatory requirement in R10 through R15.
# Mocked tests verify script safety and fail-closed contracts; they are NOT
# reported as real Kafka runtime qualification evidence.
# ==============================================================================

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TMP_BASE="$(mktemp -d "${TMPDIR:-/tmp}/kiq-pr01-fix02.XXXXXX")"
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

printf "=== KIQ-PR01-FIX02 Review Remediation Regression Tests (R10-R15) ===\n"

# ==============================================================================
# R10 & R15 — Stateful Mock Integration Runner Exercising Real Failure Paths
# ==============================================================================
R10_DIR="${TMP_BASE}/r10"
R10_STATE="${R10_DIR}/state"
mkdir -p "$R10_STATE"

# Stateful Docker mock supporting full IT01-IT17 + NET01 + NET04 + fault injection
make_mock_bin "$R10_DIR" "docker" '
STATE_DIR="${MOCK_R10_STATE}"
LOG_FILE="${STATE_DIR}/docker.log"
printf "%s\n" "$*" >> "$LOG_FILE"

if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.30.0"; exit 0; fi
if [ "$1" = "version" ]; then echo "Docker Client=29 Server=29 Arch=arm64"; exit 0; fi
if [ "$1" = "context" ] && [ "$2" = "show" ]; then echo "desktop-linux"; exit 0; fi
if [ "$1" = "context" ] && [ "$2" = "inspect" ]; then echo "unix:///var/run/docker.sock"; exit 0; fi
if [ "$1" = "info" ]; then
    if [[ "$*" == *"{{.ID}}"* ]]; then
        echo "${MOCK_R10_DAEMON_ID:-mock-daemon-r10}"
        exit 0
    fi
    echo "linux|aarch64|8|17179869184|/var/lib/docker|overlay2|Docker Desktop"
    exit 0
fi
if [ "$1" = "image" ] && [ "$2" = "inspect" ]; then exit 0; fi
if [ "$1" = "stats" ]; then echo "0.5%|512MiB / 2GiB"; exit 0; fi

if [ "$1" = "inspect" ]; then
    # IT14 container inspect matching integration or local-dev profile
    if [ "${MOCK_R10_PROFILE:-local-dev}" = "integration" ]; then
        echo "[{\"HostConfig\":{\"Memory\":3758096384,\"NanoCpus\":2000000000},\"Config\":{\"Env\":[\"KAFKA_HEAP_OPTS=-Xmx2G -Xms2G\"]}}]"
    else
        echo "[{\"HostConfig\":{\"Memory\":2147483648,\"NanoCpus\":2000000000},\"Config\":{\"Env\":[\"KAFKA_HEAP_OPTS=-Xmx1G -Xms1G\"]}}]"
    fi
    exit 0
fi

if [ "$1" = "run" ]; then
    case "$*" in
        *"--entrypoint df"*)
            printf "Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/vda1 104857600 10485760 94371840 10%% /var/lib/kafka/data\n"
            exit 0 ;;
        *"kafka-broker-api-versions"*)
            # F03: Simulate broken client pre-check (e.g. image unavailable before negative test)
            if [ "${MOCK_R10_FAULT:-}" = "net04_precheck_err" ] && [[ "$*" == *"kafka-1:19092"* ]] && [ -f "${STATE_DIR}/topics_created" ] && [ -f "${STATE_DIR}/persist_done" ]; then
                echo "Unable to find image '\''confluentinc/cp-kafka:7.5.0'\'' locally" >&2
                exit 1
            fi
            # F03: Simulate Docker/image prerequisite error on NET04 negative probe
            if [ "${MOCK_R10_FAULT:-}" = "net04_prereq_err" ] && [[ "$*" == *":19694"* ]]; then
                echo "Unable to find image '\''confluentinc/cp-kafka:7.5.0'\'' locally" >&2
                exit 1
            fi
            # NET04 unreachable port check
            if [[ "$*" == *":19694"* ]]; then
                echo "Connection to node -1 could not be established" >&2
                exit 1
            fi
            printf "kafka-1:19092 (id: 1 rack: rack-1) -> (ApiVersion)\n"
            printf "kafka-2:19093 (id: 2 rack: rack-2) -> (ApiVersion)\n"
            printf "kafka-3:19094 (id: 3 rack: rack-3) -> (ApiVersion)\n"
            exit 0 ;;
        *"kafka-cluster cluster-id"*)
            printf "Cluster ID: mock-cluster-r10\n"
            exit 0 ;;
        *"kafka-topics"*"--list"*)
            exit 0 ;;
        *"kafka-topics"*"--create"*)
            exit 0 ;;
        *"kafka-topics"*"--describe"*)
            t_name="$(echo "$*" | awk "{for(i=1;i<=NF;i++) if(\$i==\"--topic\"){print \$(i+1); exit}}")"
            printf "Topic: %s TopicId: x PartitionCount: 3 ReplicationFactor: 3 Configs: min.insync.replicas=2\n" "$t_name"
            printf "Topic: %s Partition: 0 Leader: 1 Replicas: 1,2,3 Isr: 1,2,3\n" "$t_name"
            printf "Topic: %s Partition: 1 Leader: 2 Replicas: 2,3,1 Isr: 2,3,1\n" "$t_name"
            printf "Topic: %s Partition: 2 Leader: 3 Replicas: 3,1,2 Isr: 3,1,2\n" "$t_name"
            exit 0 ;;
        *"kafka-console-producer"*)
            cat > "${STATE_DIR}/last_probe_msg"
            exit 0 ;;
        *"kafka-console-consumer"*)
            cat "${STATE_DIR}/last_probe_msg"
            exit 0 ;;
        *"kafka-topics"*"--delete"*)
            exit 0 ;;
    esac
    exit 0
fi

if [ "$1" = "ps" ]; then
    for a in "$@"; do
        if [[ "$a" == volume=* ]]; then exit 0; fi
    done
    if [ ! -f "${STATE_DIR}/started" ]; then
        exit 0
    fi
    for a in "$@"; do
        if [[ "$a" == *"{{.ID}}|{{.Label \"com.docker.compose.project.working_dir\"}}"* ]]; then
            echo "c4|'"${REPO_ROOT}"'"
            exit 0
        fi
        if [[ "$a" == *"working_dir"* ]]; then
            echo "'"${REPO_ROOT}"'"
            exit 0
        fi
        if [[ "$a" == *"{{.Label \"com.docker.compose.service\"}}"* ]]; then
            printf "zookeeper-1|running|Up 10s (healthy)|c1\n"
            printf "zookeeper-2|running|Up 10s (healthy)|c2\n"
            printf "zookeeper-3|running|Up 10s (healthy)|c3\n"
            printf "kafka-1|running|Up 10s (healthy)|c4\n"
            printf "kafka-2|running|Up 10s (healthy)|c5\n"
            if [ -f "${STATE_DIR}/k3_stopped" ]; then
                printf "kafka-3|exited|Exited (0)|c6\n"
            else
                printf "kafka-3|running|Up 10s (healthy)|c6\n"
            fi
            exit 0
        fi
    done
    echo "c4"
    exit 0
fi

if [ "$1" = "network" ] && [ "$2" = "ls" ]; then
    exit 0
fi

if [ "$1" = "volume" ] && [ "$2" = "ls" ]; then
    if [ -f "${STATE_DIR}/vols_exist" ] && [ ! -f "${STATE_DIR}/vols_purged" ]; then
        for vk in zookeeper-1-data zookeeper-1-logs zookeeper-2-data zookeeper-2-logs zookeeper-3-data zookeeper-3-logs kafka-1-data kafka-2-data kafka-3-data; do
            printf "%s_%s\n" "${COMPOSE_PROJECT_NAME}" "$vk"
        done
    fi
    exit 0
fi

if [ "$1" = "volume" ] && [ "$2" = "inspect" ]; then
    vol="${@: -1}"
    vk="${vol#${COMPOSE_PROJECT_NAME}_}"
    fmt="$4"
    if [[ "$fmt" == *"|"* ]]; then
        printf "%s|%s|%s\n" "${COMPOSE_PROJECT_NAME}" "$vk" "'"${REPO_ROOT}"'"
    else
        printf "%s\n" "'"${REPO_ROOT}"'"
    fi
    exit 0
fi

if [ "$1" = "volume" ] && [ "$2" = "rm" ]; then
    if [ "${MOCK_R10_FAULT:-}" = "cleanup_fail" ]; then
        echo "volume busy" >&2
        exit 1
    fi
    touch "${STATE_DIR}/vols_purged"
    exit 0
fi

if [ "$1" = "compose" ]; then
    case "$*" in
        *"config --quiet"*) exit 0 ;;
        *"config --format json"*)
            echo "{\"volumes\":{\"zookeeper-1-data\":{},\"zookeeper-1-logs\":{},\"zookeeper-2-data\":{},\"zookeeper-2-logs\":{},\"zookeeper-3-data\":{},\"zookeeper-3-logs\":{},\"kafka-1-data\":{},\"kafka-2-data\":{},\"kafka-3-data\":{}}}"
            exit 0 ;;
        *" ps -q kafka-1"*) echo "c4"; exit 0 ;;
        *" up -d "*)
            touch "${STATE_DIR}/started" "${STATE_DIR}/vols_exist"
            if [ "${MOCK_R10_FAULT:-}" = "sigterm_midrun" ] && [ -f "${STATE_DIR}/topics_created" ]; then
                # Signal runner PID during IT06/IT10 and wait briefly for trap
                if [ -f "${STATE_DIR}/runner.pid" ]; then
                    kill -TERM "$(cat "${STATE_DIR}/runner.pid")" 2>/dev/null || true
                    sleep 2
                fi
            fi
            exit 0 ;;
        *" stop kafka-3"*) touch "${STATE_DIR}/k3_stopped"; exit 0 ;;
        *" start kafka-3"*) rm -f "${STATE_DIR}/k3_stopped"; exit 0 ;;
        *" stop"*)
            if [ "${MOCK_R10_FAULT:-}" = "fail_stop" ]; then
                echo "simulated stop failure" >&2
                exit 1
            fi
            exit 0 ;;
        *" down"*)
            if [ "${MOCK_R10_FAULT:-}" = "fail_down" ] && [ ! -f "${STATE_DIR}/down_failed_once" ]; then
                touch "${STATE_DIR}/down_failed_once"
                echo "simulated down failure" >&2
                exit 1
            fi
            if [ "${MOCK_R10_FAULT:-}" = "corrupt_manifest_before_cleanup" ] && [ -f "${STATE_DIR}/manifest_path" ]; then
                rm -f "$(cat "${STATE_DIR}/manifest_path")"
            fi
            rm -f "${STATE_DIR}/started"
            exit 0 ;;
        *"exec -T zookeeper-1"*) printf "Mode: leader\n"; exit 0 ;;
        *"exec -T zookeeper-2"*) printf "Mode: follower\n"; exit 0 ;;
        *"exec -T zookeeper-3"*) printf "Mode: follower\n"; exit 0 ;;
        *"kafka-broker-api-versions"*)
            printf "kafka-1:19092 (id: 1 rack: rack-1) -> (ApiVersion)\n"
            printf "kafka-2:19093 (id: 2 rack: rack-2) -> (ApiVersion)\n"
            if [ ! -f "${STATE_DIR}/k3_stopped" ]; then
                printf "kafka-3:19094 (id: 3 rack: rack-3) -> (ApiVersion)\n"
            fi
            exit 0 ;;
        *"kafka-cluster cluster-id"*) printf "Cluster ID: mock-cluster-r10\n"; exit 0 ;;
        *"--under-replicated-partitions"*) exit 0 ;;
        *"--unavailable-partitions"*) exit 0 ;;
        *"--under-min-isr-partitions"*) exit 0 ;;
        *"kafka-consumer-groups"*) exit 0 ;;
        *"df -Ph"*) printf "Filesystem Size Used Avail Use%% Mounted on\n/dev/vda1 100G 10G 90G 10%% /var/lib/kafka/data\n"; exit 0 ;;
        *"kafka-topics"*"--list"*)
            if [ -f "${STATE_DIR}/topics_created" ]; then
                printf "high-throughput-events\nmedium-throughput-events\nlow-latency-commands\naudit-logs\nuser-state-changelog\n"
            fi
            exit 0 ;;
        *"kafka-topics"*"--create"*"kiq-it-persist-"*)
            if [ "${MOCK_R10_FAULT:-}" = "fail_persist_create" ]; then
                echo "simulated persist topic creation failure" >&2
                exit 1
            fi
            if [ "${MOCK_R10_FAULT:-}" = "missing_manifest_before_fail" ]; then
                rm -f "${IT_MANIFEST_DIR}"/*.json
                exit 1
            fi
            exit 0 ;;
        *"kafka-topics"*"--create"*)
            case "$*" in
                *"user-state-changelog"*) touch "${STATE_DIR}/topics_created" ;;
            esac
            exit 0 ;;
        *"kafka-topics"*"--describe"*"kiq-readiness-probe-"*)
            t_name="$(echo "$*" | awk "{for(i=1;i<=NF;i++) if(\$i==\"--topic\"){print \$(i+1); exit}}")"
            printf "Topic: %s TopicId: x PartitionCount: 3 ReplicationFactor: 3 Configs: min.insync.replicas=2\n" "$t_name"
            printf "Topic: %s Partition: 0 Leader: 1 Replicas: 1,2,3 Isr: 1,2,3\n" "$t_name"
            printf "Topic: %s Partition: 1 Leader: 2 Replicas: 2,3,1 Isr: 2,3,1\n" "$t_name"
            printf "Topic: %s Partition: 2 Leader: 3 Replicas: 3,1,2 Isr: 3,1,2\n" "$t_name"
            exit 0 ;;
        *"kafka-topics"*"--describe"*"high-throughput-events"*)
            printf "Topic: high-throughput-events TopicId: a PartitionCount: 12 ReplicationFactor: 3 Configs: min.insync.replicas=2\n"; exit 0 ;;
        *"kafka-topics"*"--describe"*"medium-throughput-events"*)
            printf "Topic: medium-throughput-events TopicId: b PartitionCount: 6 ReplicationFactor: 3 Configs: min.insync.replicas=2\n"; exit 0 ;;
        *"kafka-topics"*"--describe"*"low-latency-commands"*)
            printf "Topic: low-latency-commands TopicId: c PartitionCount: 3 ReplicationFactor: 3 Configs: min.insync.replicas=2\n"; exit 0 ;;
        *"kafka-topics"*"--describe"*"audit-logs"*)
            printf "Topic: audit-logs TopicId: d PartitionCount: 12 ReplicationFactor: 3 Configs: min.insync.replicas=2\n"; exit 0 ;;
        *"kafka-topics"*"--describe"*"user-state-changelog"*)
            printf "Topic: user-state-changelog TopicId: e PartitionCount: 6 ReplicationFactor: 3 Configs: min.insync.replicas=2\n"; exit 0 ;;
        *"kafka-configs"*"--alter"*"retention.ms=123456789"*)
            echo "123456789" > "${STATE_DIR}/llc_retention"
            exit 0 ;;
        *"kafka-configs"*"--alter"*"retention.ms=86400000"*)
            if [ "${MOCK_R10_FAULT:-}" = "fail_restore" ]; then
                exit 1
            fi
            echo "86400000" > "${STATE_DIR}/llc_retention"
            exit 0 ;;
        *"kafka-configs"*"low-latency-commands"*)
            ret="$(cat "${STATE_DIR}/llc_retention" 2>/dev/null || echo 86400000)"
            printf "  min.insync.replicas=2\n  compression.type=lz4\n  retention.ms=%s\n  segment.ms=600000\n  max.message.bytes=1048576\n" "$ret"
            exit 0 ;;
        *"kafka-configs"*"audit-logs"*)
            printf "  min.insync.replicas=2\n  compression.type=lz4\n  retention.ms=2592000000\n  segment.ms=600000\n  max.message.bytes=1048576\n"
            exit 0 ;;
        *"kafka-configs"*"user-state-changelog"*)
            printf "  min.insync.replicas=2\n  cleanup.policy=compact\n  compression.type=lz4\n  segment.ms=600000\n  min.cleanable.dirty.ratio=0.5\n"
            exit 0 ;;
        *"kafka-configs"*)
            printf "  min.insync.replicas=2\n  compression.type=lz4\n  retention.ms=604800000\n  segment.ms=600000\n  max.message.bytes=1048576\n"
            exit 0 ;;
        *"kafka-console-producer"*)
            t_name="$(echo "$*" | awk "{for(i=1;i<=NF;i++) if(\$i==\"--topic\"){print \$(i+1); exit}}")"
            cat > "${STATE_DIR}/msg_${t_name}"
            exit 0 ;;
        *"kafka-console-consumer"*)
            t_name="$(echo "$*" | awk "{for(i=1;i<=NF;i++) if(\$i==\"--topic\"){print \$(i+1); exit}}")"
            cat "${STATE_DIR}/msg_${t_name}"
            exit 0 ;;
        *"kafka-topics"*"--delete"*)
            exit 0 ;;
        *" logs "*)
            printf "mock broker log line\n"
            exit 0 ;;
    esac
fi
exit 0
'

run_r10_scenario() {
    local name="$1"
    local fault="$2"
    local sc_dir="${R10_STATE}/${name}"
    local m_dir="${sc_dir}/manifests"
    local e_dir="${sc_dir}/evidence"
    mkdir -p "$sc_dir" "$m_dir" "$e_dir"

    local out="" rc=0
    out="$(MOCK_R10_STATE="$sc_dir" MOCK_R10_FAULT="$fault" \
        KIQ_DOCKER_BIN="${R10_DIR}/docker" \
        IT_PROJECT_NAME="kiq-pr01-it-${name}" \
        IT_MANIFEST_DIR="$m_dir" \
        IT_EVIDENCE_DIR="$e_dir" \
        PREFLIGHT_SKIP_HOST_PORT_BIND_TEST=true \
        READINESS_POLL_INTERVAL_SECONDS=1 \
        "${REPO_ROOT}/tests/integration/run_integration_tests.sh" 2>&1)" || rc=$?
    printf "%s\n" "$out" > "${sc_dir}/output.log"
    printf "%d\n" "$rc"
}

# RF2_R10_1 & RF2_R10_8: Unexpected failure during persistence-topic creation -> finalizes ONCE, saves evidence, purges, exits 1
rc="$(run_r10_scenario "persistfail" "fail_persist_create")"
out="$(cat "${R10_STATE}/persistfail/output.log")"
fin_cnt="$(printf "%s\n" "$out" | grep -c "=== T3/T4 Qualification Summary ===" || true)"
if [ "$rc" -eq 1 ] && [ "$fin_cnt" -eq 1 ] && \
   printf "%s" "$out" | grep -q "\[FAIL\]    IT10" && \
   printf "%s" "$out" | grep -q "\[NOT_RUN\] IT17" && \
   [ -f "${R10_STATE}/persistfail/evidence/kiq-pr01-it-persistfail/unexpected_error.txt" ] && \
   [ -f "${R10_STATE}/persistfail/vols_purged" ] && \
   [ ! -f "${R10_STATE}/persistfail/manifests/kiq-pr01-it-persistfail.json" ]; then
    pass_test "RF2_R10_1" "Unexpected persist-topic failure triggers global finalization, preserves evidence, purges, exits 1"
    pass_test "RF2_R10_8" "Finalization executed exactly once (summary count=${fin_cnt})"
else
    printf "DEBUG persistfail output tail:\n%s\n" "$(tail -n 20 "${R10_STATE}/persistfail/output.log")" >&2
    fail_test "RF2_R10_1" "Unexpected persist-topic failure handling failed (rc=${rc}, fin_cnt=${fin_cnt})"
    fail_test "RF2_R10_8" "Finalization count check failed (fin_cnt=${fin_cnt})"
fi

# RF2_R10_2: Unexpected failure during stop/start -> finalizes, saves evidence, purges, exits 1
rc="$(run_r10_scenario "stopfail" "fail_stop")"
if [ "$rc" -eq 1 ] && [ -f "${R10_STATE}/stopfail/vols_purged" ] && \
   [ -f "${R10_STATE}/stopfail/evidence/kiq-pr01-it-stopfail/ledger.tsv" ]; then
    pass_test "RF2_R10_2" "Unexpected stop/start failure triggers global finalization, evidence capture, and purge"
else
    fail_test "RF2_R10_2" "Stop/start unexpected failure handling failed (rc=${rc})"
fi

# RF2_R10_3: Unexpected failure during down/up -> finalizes, saves evidence, purges, exits 1
rc="$(run_r10_scenario "downfail" "fail_down")"
if [ "$rc" -eq 1 ] && [ -f "${R10_STATE}/downfail/vols_purged" ] && \
   [ -f "${R10_STATE}/downfail/evidence/kiq-pr01-it-downfail/ledger.tsv" ]; then
    pass_test "RF2_R10_3" "Unexpected down/up failure triggers global finalization, evidence capture, and purge"
else
    fail_test "RF2_R10_3" "Down/up unexpected failure handling failed (rc=${rc})"
fi

# RF2_R10_4: SIGTERM during active run -> finalizes, saves signal evidence, purges, exits 143
sc_sig="${R10_STATE}/sigterm"
mkdir -p "$sc_sig/manifests" "$sc_sig/evidence"
sig_rc=0
sh -c 'echo "$$" > "$1"; shift; exec "$@"' _ "${sc_sig}/runner.pid" \
    env MOCK_R10_STATE="$sc_sig" MOCK_R10_FAULT="sigterm_midrun" \
        KIQ_DOCKER_BIN="${R10_DIR}/docker" \
        IT_PROJECT_NAME="kiq-pr01-it-sigterm" \
        IT_MANIFEST_DIR="${sc_sig}/manifests" \
        IT_EVIDENCE_DIR="${sc_sig}/evidence" \
        PREFLIGHT_SKIP_HOST_PORT_BIND_TEST=true \
        READINESS_POLL_INTERVAL_SECONDS=1 \
        "${REPO_ROOT}/tests/integration/run_integration_tests.sh" >"${sc_sig}/output.log" 2>&1 || sig_rc=$?
if [ "$sig_rc" -eq 143 ] && [ -f "${sc_sig}/vols_purged" ] && \
   [ -f "${sc_sig}/evidence/kiq-pr01-it-sigterm/signal.txt" ]; then
    pass_test "RF2_R10_4" "SIGTERM during active run triggers finalization, saves signal evidence, purges, exits 143"
else
    printf "DEBUG sigterm output tail:\n%s\n" "$(tail -n 20 "${sc_sig}/output.log")" >&2
    fail_test "RF2_R10_4" "SIGTERM finalization failed (rc=${sig_rc})"
fi

# RF2_R10_5: Missing ownership manifest at cleanup time refuses purge and exits 1
rc="$(run_r10_scenario "nomanifest" "missing_manifest_before_fail")"
if [ "$rc" -eq 1 ] && [ ! -f "${R10_STATE}/nomanifest/vols_purged" ] && \
   grep -q "Ownership manifest verification failed" "${R10_STATE}/nomanifest/output.log"; then
    pass_test "RF2_R10_5" "Missing ownership manifest at cleanup refuses purge (zero volumes deleted, exit 1)"
else
    fail_test "RF2_R10_5" "Missing manifest guard failed (rc=${rc})"
fi

# RF2_R10_6: Cleanup failure preserves ownership manifest on disk and exits 1
rc="$(run_r10_scenario "cleanfail" "cleanup_fail")"
if [ "$rc" -eq 1 ] && [ -f "${R10_STATE}/cleanfail/manifests/kiq-pr01-it-cleanfail.json" ] && \
   grep -q "CLEANUP FAILURE" "${R10_STATE}/cleanfail/output.log"; then
    pass_test "RF2_R10_6" "Cleanup failure preserves ownership manifest for manual recovery and exits 1"
else
    fail_test "RF2_R10_6" "Cleanup failure did not preserve manifest (rc=${rc})"
fi

# RF2_R15_1 & RF2_R15_2 & RF2_R15_4: Full mocked happy path verifies IT09 exact drift+restore, NET04 structured JSON, and exit 3 when NET03 BLOCKED
rc="$(run_r10_scenario "happypath" "none")"
out="$(cat "${R10_STATE}/happypath/output.log")"
if [ "$rc" -eq 3 ] && \
   printf "%s" "$out" | grep -q "\[PASS\]    IT09 — Exact retention.ms drift detected and topic restoration verified" && \
   printf "%s" "$out" | grep -q "\[PASS\]    NET04 — Client context pre-verified; structured JSON verified" && \
   printf "%s" "$out" | grep -q "\[PASS\]    IT17" && \
   printf "%s" "$out" | grep -q "Verdict: QUALIFICATION_PENDING"; then
    pass_test "RF2_R15_1" "Full mocked qualification run verifies structured NET04 JSON, exact IT09 drift+restore, and exit 3 while NET03=BLOCKED"
else
    fail_test "RF2_R15_1" "Full mocked qualification run failed (rc=${rc})"
fi

# RF2_R15_2: IT09 fails when restoration fails (even if drift was detected)
rc="$(run_r10_scenario "restorefail" "fail_restore")"
out="$(cat "${R10_STATE}/restorefail/output.log")"
if [ "$rc" -eq 1 ] && printf "%s" "$out" | grep -q "\[FAIL\]    IT09 — Failed to restore"; then
    pass_test "RF2_R15_2" "IT09 fails explicitly when post-drift topic restoration fails"
else
    fail_test "RF2_R15_2" "IT09 failed to catch restoration failure (rc=${rc})"
fi

# RF3_F03_1: NET04 rejects Docker/image prerequisite failure (never false PASS) (F03)
rc="$(run_r10_scenario "net04prereq" "net04_prereq_err")"
out="$(cat "${R10_STATE}/net04prereq/output.log")"
if [ "$rc" -eq 1 ] && printf "%s" "$out" | grep -q "\[FAIL\]    NET04 — Structured NET04 assertion failed: unreachable endpoint failed due to client/Docker prerequisite error"; then
    pass_test "RF3_F03_1" "NET04 rejects client/image prerequisite error as FAIL (never false negative-test PASS)"
else
    fail_test "RF3_F03_1" "NET04 did not reject prerequisite error cleanly (rc=${rc})"
fi

# ==============================================================================
# R11 — Uncertain Readiness Topic Ownership (6 executable tests)
# ==============================================================================
R11_DIR="${TMP_BASE}/r11"
R11_LOG="${R11_DIR}/probe.log"
make_mock_bin "$R11_DIR" "probe-mock" '
printf "%s\n" "$*" >> "'"${R11_LOG}"'"
tool="$1"; shift
case "$tool:$*" in
    kafka-broker-api-versions:*)
        printf "b1:9092 (id: 1 rack: r1) -> (ApiVersion)\n"
        printf "b2:9093 (id: 2 rack: r2) -> (ApiVersion)\n"
        printf "b3:9094 (id: 3 rack: r3) -> (ApiVersion)\n"
        exit 0 ;;
    kafka-cluster:*) printf "Cluster ID: cid-r11\n"; exit 0 ;;
    kafka-topics:*--list*)
        case "${MOCK_R11_MODE:-}" in
            preexists)
                printf "kiq-readiness-probe-%s\n" "${KIQ_PROBE_RUN_ID}"
                exit 0 ;;
            ambiguous_timeout)
                if [ -f "'"${R11_DIR}"'/created_flag" ]; then
                    printf "kiq-readiness-probe-%s\n" "${KIQ_PROBE_RUN_ID}"
                fi
                exit 0 ;;
            delayed_delete)
                if [ -f "'"${R11_DIR}"'/deleted_flag" ]; then
                    cnt="$(cat "'"${R11_DIR}"'/poll_cnt" 2>/dev/null || echo 0)"
                    cnt=$((cnt + 1))
                    echo "$cnt" > "'"${R11_DIR}"'/poll_cnt"
                    if [ "$cnt" -le 2 ]; then
                        printf "kiq-readiness-probe-%s\n" "${KIQ_PROBE_RUN_ID}"
                    fi
                fi
                exit 0 ;;
            cleanup_list_fail)
                if [ -f "'"${R11_DIR}"'/deleted_flag" ]; then
                    echo "Error: list failed" >&2
                    exit 1
                fi
                exit 0 ;;
            *) exit 0 ;;
        esac ;;
    kafka-topics:*--create*)
        touch "'"${R11_DIR}"'/created_flag"
        if [ "${MOCK_R11_MODE:-}" = "ambiguous_timeout" ]; then
            sleep 15
        fi
        exit 0 ;;
    kafka-topics:*--describe*)
        t_name="$(echo "$*" | awk "{for(i=1;i<=NF;i++) if(\$i==\"--topic\"){print \$(i+1); exit}}")"
        printf "Topic: %s TopicId: x PartitionCount: 3 ReplicationFactor: 3 Configs: min.insync.replicas=2\n" "$t_name"
        printf "Topic: %s Partition: 0 Leader: 1 Replicas: 1,2,3 Isr: 1,2,3\n" "$t_name"
        printf "Topic: %s Partition: 1 Leader: 2 Replicas: 2,3,1 Isr: 2,3,1\n" "$t_name"
        printf "Topic: %s Partition: 2 Leader: 3 Replicas: 3,1,2 Isr: 3,1,2\n" "$t_name"
        exit 0 ;;
    kafka-console-producer:*) cat >/dev/null; exit 0 ;;
    kafka-console-consumer:*) printf "kiq-pr01-probe:%s:ok\n" "${KIQ_PROBE_RUN_ID}"; exit 0 ;;
    kafka-topics:*--delete*) touch "'"${R11_DIR}"'/deleted_flag"; exit 0 ;;
esac
exit 0
'

# RF2_R11_1: Pre-existing topic with identical run ID rejected at topic_collision before create & zero delete
: > "$R11_LOG"; rm -f "${R11_DIR}"/*_flag "${R11_DIR}/poll_cnt"
rc=0
out="$(MOCK_R11_MODE=preexists KIQ_PROBE_RUN_ID="dup11" KIQ_PROBE_CMD_RUNNER="${R11_DIR}/probe-mock" \
    "${REPO_ROOT}/scripts/readiness-probe.sh" --mode external --expected-cluster-id "cid-r11" --bootstrap-servers "b1:9092" --json 2>/dev/null)" || rc=$?
if [ "$rc" -eq 1 ] && printf "%s" "$out" | grep -q '"failed_stage": "topic_collision"' && \
   ! grep -Eq -- '--create|--delete' "$R11_LOG"; then
    pass_test "RF2_R11_1" "Pre-existing probe topic rejected at topic_collision (zero --create, zero --delete)"
else
    fail_test "RF2_R11_1" "Pre-existing probe topic collision check failed (rc=${rc})"
fi

# RF2_R11_2: Topic create timeout with ambiguous ownership does NOT auto-delete
: > "$R11_LOG"; rm -f "${R11_DIR}"/*_flag "${R11_DIR}/poll_cnt"
rc=0
out="$(MOCK_R11_MODE=ambiguous_timeout KIQ_PROBE_RUN_ID="amb11" KIQ_PROBE_CMD_RUNNER="${R11_DIR}/probe-mock" \
    COMMAND_TIMEOUT_SECONDS=2 READINESS_PROBE_TIMEOUT_SECONDS=4 \
    "${REPO_ROOT}/scripts/readiness-probe.sh" --mode external --expected-cluster-id "cid-r11" --bootstrap-servers "b1:9092" --json 2>/dev/null)" || rc=$?
if [ "$rc" -eq 1 ] && printf "%s" "$out" | grep -q '"failed_stage": "topic_create_timeout"' && \
   printf "%s" "$out" | grep -q 'uncertain_ownership_retained_for_manual_inspection:kiq-readiness-probe-amb11' && \
   ! grep -q -- '--delete' "$R11_LOG"; then
    pass_test "RF2_R11_2" "Ambiguous topic-create timeout retains topic for manual inspection (zero --delete)"
else
    fail_test "RF2_R11_2" "Ambiguous create timeout check failed (rc=${rc})"
fi

# RF2_R11_3: Delayed topic deletion (present for 2 polls, absent on 3rd) succeeds with verified_deleted
: > "$R11_LOG"; rm -f "${R11_DIR}"/*_flag "${R11_DIR}/poll_cnt"
rc=0
out="$(MOCK_R11_MODE=delayed_delete KIQ_PROBE_RUN_ID="del11" KIQ_PROBE_CMD_RUNNER="${R11_DIR}/probe-mock" \
    KIQ_PROBE_CLEANUP_TIMEOUT_SECONDS=8 \
    "${REPO_ROOT}/scripts/readiness-probe.sh" --mode external --expected-cluster-id "cid-r11" --bootstrap-servers "b1:9092" --json 2>/dev/null)" || rc=$?
if [ "$rc" -eq 0 ] && printf "%s" "$out" | grep -q '"cleanup_status": "verified_deleted"'; then
    pass_test "RF2_R11_3" "Delayed topic deletion polled until verified absent (verified_deleted, exit 0)"
else
    fail_test "RF2_R11_3" "Delayed topic deletion check failed (rc=${rc})"
fi

# RF2_R11_4: Cleanup --list failure after acknowledged delete fails closed
: > "$R11_LOG"; rm -f "${R11_DIR}"/*_flag "${R11_DIR}/poll_cnt"
rc=0
out="$(MOCK_R11_MODE=cleanup_list_fail KIQ_PROBE_RUN_ID="clf11" KIQ_PROBE_CMD_RUNNER="${R11_DIR}/probe-mock" \
    "${REPO_ROOT}/scripts/readiness-probe.sh" --mode external --expected-cluster-id "cid-r11" --bootstrap-servers "b1:9092" --json 2>/dev/null)" || rc=$?
if [ "$rc" -eq 1 ] && printf "%s" "$out" | grep -q '"failed_stage": "cleanup"' && \
   printf "%s" "$out" | grep -q 'cleanup_verify_list_failed'; then
    pass_test "RF2_R11_4" "Cleanup verification list failure fails closed (exit 1)"
else
    fail_test "RF2_R11_4" "Cleanup list failure check failed (rc=${rc})"
fi

# ==============================================================================
# R12 — Strict Purge Ownership (6 executable tests)
# ==============================================================================
R12_DIR="${TMP_BASE}/r12"
R12_LOG="${R12_DIR}/docker.log"
make_mock_bin "$R12_DIR" "docker" '
printf "%s\n" "$*" >> "'"${R12_LOG}"'"
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.30.0"; exit 0; fi
if [ "$1" = "info" ]; then
    if [[ "$*" == *"{{.ID}}"* ]]; then
        if [ "${MOCK_R12_DAEMON_ID:-mock-daemon-A}" = "FAIL" ]; then
            echo "daemon unreachable" >&2
            exit 1
        fi
        echo "${MOCK_R12_DAEMON_ID:-mock-daemon-A}"
        exit 0
    fi
fi
if [ "$1" = "ps" ]; then
    for a in "$@"; do if [[ "$a" == volume=* ]]; then exit 0; fi; done
    case "${MOCK_R12_SCENARIO:-}" in
        missing_workdir) echo "cid1|" ; exit 0 ;;
        vol_only|diff_checkout_vol|valid_vol_only_optin|valid_manifest|missing_manifest) exit 0 ;;
        *) echo "cid1|'"${REPO_ROOT}"'" ; exit 0 ;;
    esac
fi
if [ "$1" = "network" ] && [ "$2" = "ls" ]; then
    case "${MOCK_R12_SCENARIO:-}" in
        net_ls_fail) echo "daemon error" >&2; exit 1 ;;
        net_inspect_fail) echo "r12-proj_kafka-network"; exit 0 ;;
        *) exit 0 ;;
    esac
fi
if [ "$1" = "network" ] && [ "$2" = "inspect" ]; then
    if [ "${MOCK_R12_SCENARIO:-}" = "net_inspect_fail" ]; then
        echo "permission denied" >&2
        exit 1
    fi
    echo "r12-proj"
    exit 0
fi
if [ "$1" = "compose" ] && [[ "$*" == *"config --format json"* ]]; then
    echo "{\"volumes\": {\"kafka-1-data\": {\"driver\": \"local\"}}}"
    exit 0
fi
if [ "$1" = "volume" ] && [ "$2" = "ls" ]; then
    echo "r12-proj_kafka-1-data"
    exit 0
fi
if [ "$1" = "volume" ] && [ "$2" = "inspect" ]; then
    fmt="$4"
    case "${MOCK_R12_SCENARIO:-}" in
        diff_checkout_vol)
            [[ "$fmt" == *"|"* ]] && echo "r12-proj|kafka-1-data|/other/checkout" || echo "/other/checkout" ;;
        *)
            [[ "$fmt" == *"|"* ]] && echo "r12-proj|kafka-1-data|" || echo "" ;;
    esac
    exit 0
fi
exit 0
'

# RF2_R12_1: Missing container working_dir label rejected in strict purge
: > "$R12_LOG"
if ! MOCK_R12_SCENARIO=missing_workdir KIQ_DOCKER_BIN="${R12_DIR}/docker" COMPOSE_PROJECT_NAME="r12-proj" \
    "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "r12-proj" >/dev/null 2>&1 && \
   ! grep -q "down\|volume rm" "$R12_LOG"; then
    pass_test "RF2_R12_1" "Missing container working_dir label rejected in strict purge (zero mutations)"
else
    fail_test "RF2_R12_1" "Missing container working_dir label was allowed"
fi

# RF2_R12_2: Network ls / inspect failures abort strict purge (never treated as absent)
: > "$R12_LOG"
r12_net_ok=true
MOCK_R12_SCENARIO=net_ls_fail KIQ_DOCKER_BIN="${R12_DIR}/docker" COMPOSE_PROJECT_NAME="r12-proj" \
    "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "r12-proj" >/dev/null 2>&1 && r12_net_ok=false
MOCK_R12_SCENARIO=net_inspect_fail KIQ_DOCKER_BIN="${R12_DIR}/docker" COMPOSE_PROJECT_NAME="r12-proj" \
    "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "r12-proj" >/dev/null 2>&1 && r12_net_ok=false
if [ "$r12_net_ok" = "true" ] && ! grep -q "down\|volume rm" "$R12_LOG"; then
    pass_test "RF2_R12_2" "Network ls and inspect errors abort strict purge (never treated as absent)"
else
    fail_test "RF2_R12_2" "Network inspection errors were treated as absent"
fi

# RF2_R12_3: Volume-only project without working_dir/manifest/--confirm-volume-only rejected
: > "$R12_LOG"
if ! MOCK_R12_SCENARIO=vol_only KIQ_DOCKER_BIN="${R12_DIR}/docker" COMPOSE_PROJECT_NAME="r12-proj" \
    "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "r12-proj" >/dev/null 2>&1 && \
   ! grep -q "down\|volume rm" "$R12_LOG"; then
    pass_test "RF2_R12_3" "Volume-only project without checkout evidence or --confirm-volume-only rejected"
else
    fail_test "RF2_R12_3" "Ambiguous volume-only project purge was allowed"
fi

# RF2_R12_4: Volume from different checkout rejected EVEN with --confirm-volume-only
: > "$R12_LOG"
if ! MOCK_R12_SCENARIO=diff_checkout_vol KIQ_DOCKER_BIN="${R12_DIR}/docker" COMPOSE_PROJECT_NAME="r12-proj" \
    "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "r12-proj" --confirm-volume-only >/dev/null 2>&1 && \
   ! grep -q "down\|volume rm" "$R12_LOG"; then
    pass_test "RF2_R12_4" "Volume from different checkout rejected even with --confirm-volume-only"
else
    fail_test "RF2_R12_4" "Different checkout volume was allowed"
fi

# RF2_R12_5: Missing current-run manifest rejected
: > "$R12_LOG"
if ! MOCK_R12_SCENARIO=missing_manifest KIQ_DOCKER_BIN="${R12_DIR}/docker" COMPOSE_PROJECT_NAME="r12-proj" \
    "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "r12-proj" --run-manifest "${TMP_BASE}/nonexistent.json" --run-id "run12" >/dev/null 2>&1 && \
   ! grep -q "down\|volume rm" "$R12_LOG"; then
    pass_test "RF2_R12_5" "Missing current-run manifest rejected in strict purge"
else
    fail_test "RF2_R12_5" "Missing run manifest was allowed"
fi

# RF2_R12_6: Valid daemon-bound manifest AND explicit --confirm-volume-only purges succeed
VALID_M="${TMP_BASE}/valid_m.json"
printf '{"run_id":"run12","project":"r12-proj","repo_root":"%s","docker_daemon_id":"mock-daemon-A","owned_by_current_run":true}\n' "$REPO_ROOT" > "$VALID_M"
if MOCK_R12_DAEMON_ID="mock-daemon-A" MOCK_R12_SCENARIO=valid_manifest KIQ_DOCKER_BIN="${R12_DIR}/docker" COMPOSE_PROJECT_NAME="r12-proj" \
    "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "r12-proj" --run-manifest "$VALID_M" --run-id "run12" >/dev/null 2>&1 && \
   MOCK_R12_SCENARIO=valid_vol_only_optin KIQ_DOCKER_BIN="${R12_DIR}/docker" COMPOSE_PROJECT_NAME="r12-proj" \
    "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "r12-proj" --confirm-volume-only >/dev/null 2>&1; then
    pass_test "RF2_R12_6" "Valid verified daemon-bound manifest and explicit --confirm-volume-only purges succeed"
else
    fail_test "RF2_R12_6" "Valid verified purge failed"
fi

# RF3_F01_1: Manifest created against daemon A MUST NOT authorize cleanup against daemon B (F01)
: > "$R12_LOG"
if ! MOCK_R12_DAEMON_ID="mock-daemon-B" MOCK_R12_SCENARIO=valid_manifest KIQ_DOCKER_BIN="${R12_DIR}/docker" COMPOSE_PROJECT_NAME="r12-proj" \
    "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "r12-proj" --run-manifest "$VALID_M" --run-id "run12" >/dev/null 2>&1 && \
   [ -f "$VALID_M" ] && ! grep -q "down\|volume rm" "$R12_LOG"; then
    pass_test "RF3_F01_1" "Manifest created for daemon A rejected on daemon B (zero mutations, manifest preserved)"
else
    fail_test "RF3_F01_1" "Cross-daemon manifest was accepted or caused mutation"
fi

# RF3_F01_2: Legacy manifest missing docker_daemon_id AND unverifiable current daemon ID both rejected (F01)
LEGACY_M="${TMP_BASE}/legacy_m.json"
printf '{"run_id":"run12","project":"r12-proj","repo_root":"%s","owned_by_current_run":true}\n' "$REPO_ROOT" > "$LEGACY_M"
: > "$R12_LOG"
f01_2_ok=true
MOCK_R12_DAEMON_ID="mock-daemon-A" MOCK_R12_SCENARIO=valid_manifest KIQ_DOCKER_BIN="${R12_DIR}/docker" COMPOSE_PROJECT_NAME="r12-proj" \
    "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "r12-proj" --run-manifest "$LEGACY_M" --run-id "run12" >/dev/null 2>&1 && f01_2_ok=false
MOCK_R12_DAEMON_ID="FAIL" MOCK_R12_SCENARIO=valid_manifest KIQ_DOCKER_BIN="${R12_DIR}/docker" COMPOSE_PROJECT_NAME="r12-proj" \
    "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "r12-proj" --run-manifest "$VALID_M" --run-id "run12" >/dev/null 2>&1 && f01_2_ok=false
if [ "$f01_2_ok" = "true" ] && [ -f "$LEGACY_M" ] && [ -f "$VALID_M" ] && ! grep -q "down\|volume rm" "$R12_LOG"; then
    pass_test "RF3_F01_2" "Legacy manifest without docker_daemon_id and unverifiable daemon ID rejected (zero mutations, manifests preserved)"
else
    fail_test "RF3_F01_2" "Legacy or unverifiable daemon ID manifest guard failed"
fi

# ==============================================================================
# R13 — Timeout Process-Group SIGKILL & Docker Context Consistency (5 tests)
# ==============================================================================
# RF2_R13_1: Parent exits immediately on SIGTERM while child ignores SIGTERM -> child MUST die via SIGKILL!
CHILD_F="${TMP_BASE}/r13_child.pid"
rc=0
KIQ_FORCE_PYTHON_TIMEOUT=true KIQ_TIMEOUT_KILL_GRACE_SECONDS=1 bash -c '
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"
    kiq_run_with_timeout 1 bash -c "(trap \"\" TERM; sleep 30) & echo \$! > \"'"${CHILD_F}"'\"; trap \"exit 0\" TERM; wait"
' >/dev/null 2>&1 || rc=$?
sleep 0.3
surv=false
if [ -f "$CHILD_F" ]; then
    cpid="$(cat "$CHILD_F")"
    if kill -0 "$cpid" 2>/dev/null; then
        surv=true
        kill -KILL "$cpid" 2>/dev/null || true
    fi
fi
if [ "$rc" -eq 124 ] && [ "$surv" = "false" ]; then
    pass_test "RF2_R13_1" "SIGTERM-ignoring child killed via process-group SIGKILL even when parent exits on SIGTERM"
else
    fail_test "RF2_R13_1" "Child survived parent SIGTERM exit (rc=${rc}, surv=${surv})"
fi

# RF2_R13_2: Child retains stdout/stderr descriptors -> command substitution does NOT hang!
t0="$(date +%s)"
rc=0
cap=""
cap="$(KIQ_FORCE_PYTHON_TIMEOUT=true KIQ_TIMEOUT_KILL_GRACE_SECONDS=1 bash -c '
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"
    kiq_run_with_timeout 1 bash -c "(trap \"\" TERM; sleep 30) & echo started; wait"
' 2>&1)" || rc=$?
elapsed=$(($(date +%s) - t0))
if [ "$rc" -eq 124 ] && [ "$elapsed" -le 6 ] && printf "%s" "$cap" | grep -q "started"; then
    pass_test "RF2_R13_2" "Child retaining stdout/stderr FDs terminated promptly without hanging command substitution (${elapsed}s)"
else
    fail_test "RF2_R13_2" "FD-retaining child hung or failed (rc=${rc}, elapsed=${elapsed}s)"
fi

# RF2_R13_3: Hanging Compose version detection respects COMMAND_TIMEOUT_SECONDS (rc=124)
R13_DIR="${TMP_BASE}/r13"
make_mock_bin "$R13_DIR" "docker-hang" '
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then sleep 20; exit 0; fi
exit 1
'
t0="$(date +%s)"
rc=0
COMMAND_TIMEOUT_SECONDS=2 KIQ_TIMEOUT_KILL_GRACE_SECONDS=1 KIQ_DOCKER_BIN="${R13_DIR}/docker-hang" \
    bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_detect_compose_cmd' >/dev/null 2>&1 || rc=$?
elapsed=$(($(date +%s) - t0))
if [ "$rc" -eq 124 ] && [ "$elapsed" -le 7 ]; then
    pass_test "RF2_R13_3" "Hanging 'docker compose version' bounded by COMMAND_TIMEOUT_SECONDS (rc=124 in ${elapsed}s)"
else
    fail_test "RF2_R13_3" "Compose version detection not bounded (rc=${rc}, elapsed=${elapsed}s)"
fi

# RF2_R13_4: Docker context propagation works in BOTH plugin mode (--context) AND legacy standalone mode (DOCKER_HOST)
R13_LOG="${R13_DIR}/ctx.log"
make_mock_bin "$R13_DIR" "docker-plugin-ctx" '
printf "PLUGIN:%s\n" "$*" >> "'"${R13_LOG}"'"
if [[ "$*" == *"compose version"* ]]; then echo "2.30.0"; exit 0; fi
exit 0
'
make_mock_bin "$R13_DIR" "docker-legacy-ctx" '
printf "DOCKER:%s\n" "$*" >> "'"${R13_LOG}"'"
if [[ "$*" == *"context inspect"* ]]; then echo "ssh://ops@10.50.0.10"; exit 0; fi
exit 1
'
make_mock_bin "$R13_DIR" "compose-legacy-ctx" '
printf "LEGACY:DOCKER_HOST=%s DOCKER_CONTEXT=%s ARGS=%s\n" "${DOCKER_HOST:-}" "${DOCKER_CONTEXT:-}" "$*" >> "'"${R13_LOG}"'"
if [ "$1" = "version" ]; then echo "2.28.0"; exit 0; fi
exit 0
'
: > "$R13_LOG"
DOCKER_CONTEXT="lab-remote" KIQ_DOCKER_BIN="${R13_DIR}/docker-plugin-ctx" \
    bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_load_runtime_config; kiq_compose ps' >/dev/null 2>&1
DOCKER_CONTEXT="lab-remote" KIQ_DOCKER_BIN="${R13_DIR}/docker-legacy-ctx" KIQ_LEGACY_COMPOSE_BIN="${R13_DIR}/compose-legacy-ctx" \
    bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_load_runtime_config; kiq_compose ps' >/dev/null 2>&1
if grep -q "PLUGIN:--context lab-remote compose" "$R13_LOG" && \
   grep -q "LEGACY:DOCKER_HOST=ssh://ops@10.50.0.10 DOCKER_CONTEXT=lab-remote" "$R13_LOG"; then
    pass_test "RF2_R13_4" "Docker context propagated consistently in both plugin and legacy standalone Compose modes"
else
    fail_test "RF2_R13_4" "Docker context propagation mismatch across Compose modes"
fi

# ==============================================================================
# R14 — Authoritative Storage & Daemon Identity (6 executable tests)
# ==============================================================================
R14_DIR="${TMP_BASE}/r14"
make_mock_bin "$R14_DIR" "docker" '
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.30.0"; exit 0; fi
if [ "$1" = "info" ]; then
    if [[ "$*" == *"{{.ID}}"* ]]; then
        if [ "${MOCK_R12_DAEMON_ID:-mock-daemon-A}" = "FAIL" ]; then
            echo "daemon unreachable" >&2
            exit 1
        fi
        echo "${MOCK_R12_DAEMON_ID:-mock-daemon-A}"
        exit 0
    fi
fi
if [ "$1" = "info" ]; then echo "linux|x86_64|8|17179869184|/var/lib/docker|overlay2|Ubuntu 22.04"; exit 0; fi
if [ "$1" = "context" ] && [ "$2" = "show" ]; then
    if [ "${MOCK_R14_CTX:-}" = "show_fail" ]; then exit 1; fi
    echo "default"
    exit 0
fi
if [ "$1" = "context" ] && [ "$2" = "inspect" ]; then
    case "${MOCK_R14_CTX:-}" in
        inspect_fail) exit 1 ;;
        weird_ep) echo "custom://opaque-endpoint"; exit 0 ;;
        *) echo "unix:///var/run/docker.sock"; exit 0 ;;
    esac
fi
if [ "$1" = "compose" ] && [[ "$*" == *"config --quiet"* ]]; then exit 0; fi
if [ "$1" = "ps" ] || [ "$1" = "network" ] || [ "$1" = "volume" ]; then exit 0; fi
if [ "$1" = "image" ] && [ "$2" = "inspect" ]; then
    if [ "${MOCK_R14_IMG:-cached}" = "uncached_pullable" ]; then exit 1; fi
    exit 0
fi
if [ "$1" = "manifest" ] && [ "$2" = "inspect" ]; then exit 0; fi
if [ "$1" = "run" ]; then
    case "${MOCK_R14_DISK:-90g}" in
        0g) printf "Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/vda1 61202244 58149732 0 100%% /var/lib/kafka/data\n"; exit 0 ;;
        90g) printf "Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/vda1 104857600 10485760 94371840 10%% /var/lib/kafka/data\n"; exit 0 ;;
    esac
fi
exit 0
'

# RF2_R14_1: Failed context inspect -> daemon_topology=unknown, disables client df & client socket bind
rc=0
out="$(MOCK_R14_CTX=inspect_fail PREFLIGHT_DISABLE_STORAGE_PROBE=true KIQ_DOCKER_BIN="${R14_DIR}/docker" COMPOSE_PROJECT_NAME="r14-proj" \
    "${REPO_ROOT}/scripts/preflight.sh" --json 2>/dev/null)" || rc=$?
if [ "$rc" -eq 1 ] && python3 -c '
import json, sys
d = json.loads(sys.argv[1])
by_id = {c["id"]: c["status"] for c in d["checks"]}
assert d["daemon_topology"] == "unknown"
assert by_id["daemon_identity"] == "UNKNOWN"
assert by_id["docker_storage"] == "UNKNOWN"
assert by_id["host_ports"] == "UNKNOWN"
assert d["verdict"] == "BLOCKED"
' "$out"; then
    pass_test "RF2_R14_1" "Failed context inspect sets topology=unknown, disables client assumptions, fails closed (BLOCKED)"
else
    fail_test "RF2_R14_1" "Failed context inspect handling failed (rc=${rc})"
fi

# RF2_R14_2: Unknown/opaque Docker endpoint -> daemon_topology=unknown, fails closed on unverified storage
rc=0
out="$(MOCK_R14_CTX=weird_ep PREFLIGHT_DISABLE_STORAGE_PROBE=true KIQ_DOCKER_BIN="${R14_DIR}/docker" COMPOSE_PROJECT_NAME="r14-proj" \
    "${REPO_ROOT}/scripts/preflight.sh" --json 2>/dev/null)" || rc=$?
if [ "$rc" -eq 1 ] && printf "%s" "$out" | grep -q '"daemon_topology": "unknown"' && printf "%s" "$out" | grep -q '"verdict": "BLOCKED"'; then
    pass_test "RF2_R14_2" "Unknown Docker endpoint classified as unknown and fails closed on unverified storage"
else
    fail_test "RF2_R14_2" "Unknown Docker endpoint check failed (rc=${rc})"
fi

# RF2_R14_3: Uncached pullable image -> required_images=WARNING AND unverified storage fails closed unless explicit override
rc_no_ov=0; rc_ov=0
MOCK_R14_IMG=uncached_pullable KIQ_DOCKER_BIN="${R14_DIR}/docker" PREFLIGHT_SKIP_HOST_PORT_BIND_TEST=true COMPOSE_PROJECT_NAME="r14-proj" \
    "${REPO_ROOT}/scripts/preflight.sh" --json >/dev/null 2>&1 || rc_no_ov=$?
out_ov="$(MOCK_R14_IMG=uncached_pullable PREFLIGHT_ALLOW_UNVERIFIED_STORAGE=true KIQ_DOCKER_BIN="${R14_DIR}/docker" PREFLIGHT_SKIP_HOST_PORT_BIND_TEST=true COMPOSE_PROJECT_NAME="r14-proj" \
    "${REPO_ROOT}/scripts/preflight.sh" --json 2>/dev/null)" || rc_ov=$?
if [ "$rc_no_ov" -eq 1 ] && [ "$rc_ov" -eq 0 ] && python3 -c '
import json, sys
d = json.loads(sys.argv[1])
by_id = {c["id"]: c["status"] for c in d["checks"]}
assert by_id["required_images"] == "WARNING"
assert by_id["docker_storage"] == "UNKNOWN"
assert "PREFLIGHT_ALLOW_UNVERIFIED_STORAGE=true" in d["overrides"]
assert d["verdict"] == "WARNING"
' "$out_ov"; then
    pass_test "RF2_R14_3" "Uncached pullable image fails closed on unverified storage by default and records explicit override when authorized"
else
    fail_test "RF2_R14_3" "Uncached image / override check failed (rc_no_ov=${rc_no_ov}, rc_ov=${rc_ov})"
fi

# RF2_R14_4: Confirmed insufficient storage (0 GiB) ALWAYS fails closed (FATAL) even if PREFLIGHT_ALLOW_UNVERIFIED_STORAGE=true
rc=0
out="$(MOCK_R14_DISK=0g PREFLIGHT_ALLOW_UNVERIFIED_STORAGE=true KIQ_DOCKER_BIN="${R14_DIR}/docker" PREFLIGHT_SKIP_HOST_PORT_BIND_TEST=true COMPOSE_PROJECT_NAME="r14-proj" \
    "${REPO_ROOT}/scripts/preflight.sh" --json 2>/dev/null)" || rc=$?
if [ "$rc" -eq 1 ] && printf "%s" "$out" | grep -q '"verdict": "FATAL"'; then
    pass_test "RF2_R14_4" "Confirmed insufficient storage (0 GiB) remains FATAL even when PREFLIGHT_ALLOW_UNVERIFIED_STORAGE=true"
else
    fail_test "RF2_R14_4" "Confirmed insufficient storage was bypassed (rc=${rc})"
fi

# RF2_R14_5: Confirmed sufficient storage (90 GiB) passes cleanly (exit 0)
rc=0
out="$(MOCK_R14_DISK=90g KIQ_DOCKER_BIN="${R14_DIR}/docker" PREFLIGHT_SKIP_HOST_PORT_BIND_TEST=true COMPOSE_PROJECT_NAME="r14-proj" \
    "${REPO_ROOT}/scripts/preflight.sh" --json 2>/dev/null)" || rc=$?
if [ "$rc" -eq 0 ] && python3 -c 'import json, sys; d = json.loads(sys.argv[1]); assert d["verdict"] == "PASS" and {c["id"]: c["status"] for c in d["checks"]}["docker_storage"] == "PASS"' "$out"; then
    pass_test "RF2_R14_5" "Confirmed sufficient Docker storage (90 GiB) returns PASS (exit 0)"
else
    fail_test "RF2_R14_5" "Confirmed sufficient storage failed (rc=${rc})"
fi

# RF3_F02_1: Unresolved daemon identity MUST fail closed (BLOCKED, exit 1) even when storage probe succeeds (90 GiB) AND even with PREFLIGHT_ALLOW_UNVERIFIED_STORAGE=true (F02)
rc1=0; rc2=0
out1="$(MOCK_R14_CTX=inspect_fail MOCK_R14_DISK=90g KIQ_DOCKER_BIN="${R14_DIR}/docker" COMPOSE_PROJECT_NAME="r14-proj" \
    "${REPO_ROOT}/scripts/preflight.sh" --json 2>/dev/null)" || rc1=$?
out2="$(MOCK_R14_CTX=weird_ep MOCK_R14_DISK=90g PREFLIGHT_ALLOW_UNVERIFIED_STORAGE=true KIQ_DOCKER_BIN="${R14_DIR}/docker" COMPOSE_PROJECT_NAME="r14-proj" \
    "${REPO_ROOT}/scripts/preflight.sh" --json 2>/dev/null)" || rc2=$?
if [ "$rc1" -eq 1 ] && [ "$rc2" -eq 1 ] && python3 -c '
import json, sys
for raw in sys.argv[1:3]:
    d = json.loads(raw)
    by_id = {c["id"]: c["status"] for c in d["checks"]}
    assert d["daemon_topology"] == "unknown", d
    assert by_id["docker_storage"] == "PASS", by_id
    assert by_id["daemon_identity"] == "UNKNOWN", by_id
    assert d["summary"]["mandatory_unknown"] >= 1, d["summary"]
    assert d["verdict"] == "BLOCKED", d["verdict"]
' "$out1" "$out2"; then
    pass_test "RF3_F02_1" "Unresolved daemon identity blocks startup (BLOCKED, exit 1) even when storage probe passes (90 GiB) and storage override is set"
else
    fail_test "RF3_F02_1" "Unresolved daemon identity was not enforced as mandatory precondition (rc1=${rc1}, rc2=${rc2})"
fi

printf "\nKIQ-PR01-FIX02 Review Remediation Summary: passed=%d failed=%d\n" "$PASS_COUNT" "$FAIL_COUNT"
if [ "$FAIL_COUNT" -gt 0 ]; then
    exit 1
fi
exit 0
