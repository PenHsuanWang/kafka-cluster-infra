#!/usr/bin/env bash
# ==============================================================================
# KIQ-PR02-FIX02 Targeted Lifecycle Safety Closure Regression Tests (R09-R12)
#
# Executable unit/regression tests covering all four second-round findings:
#   R09 (5 tests): Compose wrapper allowlist, down -v/--volumes rejection,
#                  leading option bypass rejection, functional diagnostic/pull/exec
#   R10 (8 tests): Shared daemon+project lifecycle lock (start vs purge,
#                  restart vs down), pre-mutation persisted identity ownership,
#                  malformed/unreadable evidence, valid cleanup, stale-lock
#                  recovery, nested restart->start re-entrancy, release errors
#   R11 (6 tests): Entrypoint marker persistence fail-closed on initialized node,
#                  missing meta after restart, broker stop failure/timeout
#                  aborts before controllers, controller stop failure aborts
#                  before start, ordered restart, core-only without aux services
#   R12 (5 tests): Exact canonical consumer offset mapping (identical pass,
#                  swapped same-sum fail, missing committed partition fail,
#                  duplicate/invalid rows fail, runner KI10 end-to-end fail)
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

PASS_COUNT=0
FAIL_COUNT=0

TMP_BASE="$(mktemp -d "${TMPDIR:-/tmp}/kiq-pr02-fix02.XXXXXX")"
cleanup_tmp() {
    chmod -R u+rwx "$TMP_BASE" 2>/dev/null || true
    rm -rf "$TMP_BASE"
}
trap cleanup_tmp EXIT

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
set -euo pipefail
${body}
EOF
    chmod +x "${dir}/${name}"
}

printf "=== KIQ-PR02-FIX02 Lifecycle Safety Closure Regression Tests (R09-R12) ===\n"

# ==============================================================================
# R09 — Compose Wrapper Mutation Restrictions (5 tests)
# ==============================================================================
R09_DIR="${TMP_BASE}/r09"
R09_LOG="${R09_DIR}/docker.log"
mkdir -p "$R09_DIR"
make_mock_bin "$R09_DIR" "docker" '
printf "%s\n" "$*" >> "'"${R09_LOG}"'"
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.30.0"; exit 0; fi
if [ "$1" = "ps" ]; then
    echo "c1|'"${REPO_ROOT}"'|kafka-1|kraft|'"${REPO_ROOT}"'/docker-compose.kraft.yml"
    exit 0
fi
if [ "$1" = "network" ] || [ "$1" = "volume" ]; then exit 0; fi
if [ "$1" = "info" ] && [[ "$*" == *"{{.ID}}"* ]]; then echo "daemon-r09"; exit 0; fi
if [ "$1" = "compose" ]; then
    echo "MOCK_COMPOSE_OK:$*"
    exit 0
fi
exit 0
'

# KRF2_R09_1: Reject direct down -v and down --volumes in BOTH zookeeper and kraft BEFORE Docker call
: > "$R09_LOG"
r09_1_ok=true
for rt in zookeeper kraft; do
    KIQ_DOCKER_BIN="${R09_DIR}/docker" KAFKA_RUNTIME="$rt" \
        "${REPO_ROOT}/scripts/compose.sh" down -v >/dev/null 2>&1 && r09_1_ok=false
    KIQ_DOCKER_BIN="${R09_DIR}/docker" KAFKA_RUNTIME="$rt" \
        "${REPO_ROOT}/scripts/compose.sh" down --volumes >/dev/null 2>&1 && r09_1_ok=false
    KIQ_DOCKER_BIN="${R09_DIR}/docker" KAFKA_RUNTIME="$rt" \
        "${REPO_ROOT}/scripts/compose.sh" down >/dev/null 2>&1 && r09_1_ok=false
done
[ -s "$R09_LOG" ] && r09_1_ok=false
if [ "$r09_1_ok" = "true" ]; then
    pass_test "KRF2_R09_1" "compose.sh rejects down, down -v, and down --volumes in both modes before Docker invocation"
else
    fail_test "KRF2_R09_1" "compose.sh allowed down or invoked Docker before rejection"
fi

# KRF2_R09_2: Reject unsupported mutating and unknown subcommands BEFORE Docker call
: > "$R09_LOG"
r09_2_ok=true
for bad_cmd in up start stop restart rm kill run create pause unpause scale cp attach watch build push boguscmd; do
    KIQ_DOCKER_BIN="${R09_DIR}/docker" KAFKA_RUNTIME=kraft \
        "${REPO_ROOT}/scripts/compose.sh" "$bad_cmd" >/dev/null 2>&1 && r09_2_ok=false
    KIQ_DOCKER_BIN="${R09_DIR}/docker" KAFKA_RUNTIME=zookeeper \
        "${REPO_ROOT}/scripts/compose.sh" "$bad_cmd" >/dev/null 2>&1 && r09_2_ok=false
done
[ -s "$R09_LOG" ] && r09_2_ok=false
if [ "$r09_2_ok" = "true" ]; then
    pass_test "KRF2_R09_2" "compose.sh allowlist rejects all unsupported mutating and unknown subcommands before Docker invocation"
else
    fail_test "KRF2_R09_2" "compose.sh allowed an unsupported subcommand or called Docker"
fi

# KRF2_R09_3: Reject leading option bypass attempts and volume flags on non-exec commands
: > "$R09_LOG"
r09_3_ok=true
KIQ_DOCKER_BIN="${R09_DIR}/docker" KAFKA_RUNTIME=kraft \
    "${REPO_ROOT}/scripts/compose.sh" -p other-proj down -v >/dev/null 2>&1 && r09_3_ok=false
KIQ_DOCKER_BIN="${R09_DIR}/docker" KAFKA_RUNTIME=kraft \
    "${REPO_ROOT}/scripts/compose.sh" --project-name other-proj down --volumes >/dev/null 2>&1 && r09_3_ok=false
KIQ_DOCKER_BIN="${R09_DIR}/docker" KAFKA_RUNTIME=kraft \
    "${REPO_ROOT}/scripts/compose.sh" -f docker-compose.yml up -d >/dev/null 2>&1 && r09_3_ok=false
KIQ_DOCKER_BIN="${R09_DIR}/docker" KAFKA_RUNTIME=zookeeper \
    "${REPO_ROOT}/scripts/compose.sh" --profile dev down -v >/dev/null 2>&1 && r09_3_ok=false
KIQ_DOCKER_BIN="${R09_DIR}/docker" KAFKA_RUNTIME=kraft \
    "${REPO_ROOT}/scripts/compose.sh" -- down -v >/dev/null 2>&1 && r09_3_ok=false
KIQ_DOCKER_BIN="${R09_DIR}/docker" KAFKA_RUNTIME=kraft \
    "${REPO_ROOT}/scripts/compose.sh" ps --volumes >/dev/null 2>&1 && r09_3_ok=false
[ -s "$R09_LOG" ] && r09_3_ok=false
if [ "$r09_3_ok" = "true" ]; then
    pass_test "KRF2_R09_3" "compose.sh rejects leading global option bypasses and volume flags before Docker invocation"
else
    fail_test "KRF2_R09_3" "compose.sh allowed an option-bypass attempt or invoked Docker"
fi

# KRF2_R09_4: Allowlisted config, ps, logs, pull, images, top, port, version, ls, and admin exec remain functional
r09_4_ok=true
for ok_cmd in config ps logs pull images top port version ls; do
    KIQ_DOCKER_BIN="${R09_DIR}/docker" KAFKA_RUNTIME=kraft \
        "${REPO_ROOT}/scripts/compose.sh" "$ok_cmd" >/dev/null 2>&1 || r09_4_ok=false
done
KIQ_DOCKER_BIN="${R09_DIR}/docker" KAFKA_RUNTIME=kraft \
    "${REPO_ROOT}/scripts/compose.sh" exec -T kafka-1 echo ok >/dev/null 2>&1 || r09_4_ok=false
KIQ_DOCKER_BIN="${R09_DIR}/docker" KAFKA_RUNTIME=zookeeper \
    "${REPO_ROOT}/scripts/compose.sh" config --quiet >/dev/null 2>&1 || r09_4_ok=false
if [ "$r09_4_ok" = "true" ]; then
    pass_test "KRF2_R09_4" "compose.sh preserves allowlisted config, ps, logs, pull, diagnostic, and admin exec commands"
else
    fail_test "KRF2_R09_4" "compose.sh broke an allowlisted command"
fi

# KRF2_R09_5: Empty arguments fail with exit 2; --help documents allowlist and privileged exec boundary
r09_5_rc=0
"${REPO_ROOT}/scripts/compose.sh" >/dev/null 2>&1 || r09_5_rc=$?
r09_5_help="$("${REPO_ROOT}/scripts/compose.sh" --help 2>&1)"
if [ "$r09_5_rc" -eq 2 ] && \
   printf "%s" "$r09_5_help" | grep -q "Allowed subcommands" && \
   printf "%s" "$r09_5_help" | grep -q "Privileged admin"; then
    pass_test "KRF2_R09_5" "compose.sh rejects empty args (exit 2) and documents allowlist + privileged exec boundary"
else
    fail_test "KRF2_R09_5" "compose.sh empty-arg/help contract failed (rc=${r09_5_rc})"
fi

# ==============================================================================
# R10 — Lifecycle Lock and Pre-Mutation Ownership (8 tests)
# ==============================================================================
R10_DIR="${TMP_BASE}/r10"
R10_STATE="${TMP_BASE}/r10_state"
R10_LOG="${R10_DIR}/docker.log"
mkdir -p "$R10_DIR" "$R10_STATE"

make_mock_bin "$R10_DIR" "inspect-r10" '
vol="$1"
case "$vol" in
    *_kraft-controller-1-metadata) nid=101 ;;
    *_kraft-controller-2-metadata) nid=102 ;;
    *_kraft-controller-3-metadata) nid=103 ;;
    *_kraft-broker-1-data) nid=1 ;;
    *_kraft-broker-2-data) nid=2 ;;
    *_kraft-broker-3-data) nid=3 ;;
esac
printf "FORMATTED|AbCdEfGhIjKlMnOpQrStUv|%s|1\n" "$nid"
'

make_mock_bin "$R10_DIR" "docker" '
printf "%s\n" "$*" >> "'"${R10_LOG}"'"
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.30.0"; exit 0; fi
if [ "$1" = "context" ] && [ "$2" = "show" ]; then echo "desktop-linux"; exit 0; fi
if [ "$1" = "context" ] && [ "$2" = "inspect" ]; then echo "unix:///var/run/docker.sock"; exit 0; fi
if [ "$1" = "info" ]; then
    if [ "${MOCK_R10_DAEMON_FAIL:-0}" = "1" ]; then exit 1; fi
    [[ "$*" == *"{{.ID}}"* ]] && { echo "daemon-r10"; exit 0; }
    echo "linux|aarch64|8|17179869184|/var/lib/docker|overlay2|Docker Desktop"
    exit 0
fi
if [ "$1" = "image" ] && [ "$2" = "inspect" ]; then exit 0; fi
if [ "$1" = "run" ] && [[ "$*" == *"--entrypoint df"* ]]; then
    printf "Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/vda1 104857600 10485760 94371840 10%% /var/lib/kafka/data\n"
    exit 0
fi
if [ "$1" = "network" ] && [ "$2" = "ls" ]; then exit 0; fi
if [ "$1" = "volume" ] && [ "$2" = "ls" ]; then
    for k in kraft-controller-1-metadata kraft-controller-2-metadata kraft-controller-3-metadata kraft-broker-1-data kraft-broker-2-data kraft-broker-3-data; do
        echo "r10-proj_${k}"
    done
    exit 0
fi
if [ "$1" = "volume" ] && [ "$2" = "inspect" ]; then
    vol="${@: -1}"
    vk="${vol#r10-proj_}"
    fmt="$4"
    [[ "$fmt" == *"|"* ]] && echo "r10-proj|${vk}|'"${REPO_ROOT}"'|kraft" || echo "'"${REPO_ROOT}"'"
    exit 0
fi
if [ "$1" = "volume" ] && [ "$2" = "rm" ]; then
    if [ "${MOCK_R10_TAMPER_LOCK_ON_RM:-0}" = "1" ]; then
        printf "{\"owner_token\":\"other-owner\"}\n" > "'"${R10_STATE}"'/identities/daemon-r10/r10-proj.init.lock"
    fi
    exit 0
fi
if [ "$1" = "ps" ]; then
    for a in "$@"; do
        if [[ "$a" == volume=* ]]; then exit 0; fi
        if [[ "$a" == *"com.kiq.runtime"* ]]; then
            echo "c1|'"${REPO_ROOT}"'|kafka-controller-1|kraft|'"${REPO_ROOT}"'/docker-compose.kraft.yml"
            exit 0
        fi
        if [[ "$a" == *"{{.Label \"com.docker.compose.service\"}}|{{.State}}"* ]]; then
            printf "kafka-controller-1|running|Up 10s (healthy)|c1\n"
            printf "kafka-controller-2|running|Up 10s (healthy)|c2\n"
            printf "kafka-controller-3|running|Up 10s (healthy)|c3\n"
            printf "kafka-1|running|Up 10s (healthy)|b1\n"
            printf "kafka-2|running|Up 10s (healthy)|b2\n"
            printf "kafka-3|running|Up 10s (healthy)|b3\n"
            exit 0
        fi
    done
    exit 0
fi
if [ "$1" = "compose" ]; then
    case "$*" in
        *"config --format json"*)
            echo "{\"volumes\":{\"kraft-controller-1-metadata\":{},\"kraft-controller-2-metadata\":{},\"kraft-controller-3-metadata\":{},\"kraft-broker-1-data\":{},\"kraft-broker-2-data\":{},\"kraft-broker-3-data\":{}}}"
            exit 0 ;;
        *" up -d kafka-controller-1"*)
            if [ "${MOCK_R10_SLOW_START:-0}" = "1" ]; then
                touch "'"${R10_DIR}"'/start_holding_lock"
                sleep 3
            fi
            exit 0 ;;
        *" stop kafka-1"*)
            if [ "${MOCK_R10_SLOW_RESTART:-0}" = "1" ]; then
                touch "'"${R10_DIR}"'/restart_holding_lock"
                sleep 3
            fi
            exit 0 ;;
        *"config --quiet"*|*" stop "*|*" up -d "*|*" down"*) exit 0 ;;
        *"kafka-metadata-quorum"*"describe --status"*)
            printf "ClusterId: AbCdEfGhIjKlMnOpQrStUv\nLeaderId: 101\nLeaderEpoch: 2\nHighWatermark: 10\nMaxFollowerLag: 0\nMaxFollowerLagTimeMs: 0\nCurrentVoters: [101, 102, 103]\n"
            exit 0 ;;
        *"kafka-metadata-quorum"*"describe --replication"*)
            printf "NodeId DirectoryId LogEndOffset Lag LastFetchTimestamp LastCaughtUpTimestamp Status\n"
            printf "101 d1 10 0 1731400000000 1731400000000 Leader\n"
            printf "102 d2 10 0 1731400000000 1731400000000 Follower\n"
            printf "103 d3 10 0 1731400000000 1731400000000 Follower\n"
            exit 0 ;;
        *"kafka-broker-api-versions"*)
            printf "kafka-1:19092 (id: 1 rack: rack-1) -> (ApiVersion)\nkafka-2:19093 (id: 2 rack: rack-2) -> (ApiVersion)\nkafka-3:19094 (id: 3 rack: rack-3) -> (ApiVersion)\n"
            exit 0 ;;
        *"kafka-cluster cluster-id"*) printf "Cluster ID: AbCdEfGhIjKlMnOpQrStUv\n"; exit 0 ;;
        *"kafka-topics"*"--list"*|*"--create"*|*"--delete"*|*"--under-"*|*"--unavailable-"*) exit 0 ;;
        *"kafka-topics"*"--describe"*)
            t_name="$(echo "$*" | awk "{for(i=1;i<=NF;i++) if(\$i==\"--topic\"){print \$(i+1); exit}}")"
            printf "Topic: %s TopicId: x PartitionCount: 3 ReplicationFactor: 3 Configs: min.insync.replicas=2\n" "$t_name"
            printf "Topic: %s Partition: 0 Leader: 1 Replicas: 1,2,3 Isr: 1,2,3\n" "$t_name"
            printf "Topic: %s Partition: 1 Leader: 2 Replicas: 2,3,1 Isr: 2,3,1\n" "$t_name"
            printf "Topic: %s Partition: 2 Leader: 3 Replicas: 3,1,2 Isr: 3,1,2\n" "$t_name"
            exit 0 ;;
        *"kafka-console-producer"*) cat > "'"${R10_DIR}"'/last_msg"; exit 0 ;;
        *"kafka-console-consumer"*) cat "'"${R10_DIR}"'/last_msg"; exit 0 ;;
        *"kafka-consumer-groups"*) exit 0 ;;
        *"df -Ph"*) printf "Filesystem Size Used Avail Use%% Mounted on\n/dev/vda1 100G 10G 90G 10%% /var/lib/kafka/data\n"; exit 0 ;;
    esac
fi
exit 0
'

write_valid_r10_id() {
    mkdir -p "${R10_STATE}/identities/daemon-r10"
    cat > "${R10_STATE}/identities/daemon-r10/r10-proj.json" <<EOF
{"schema_version":1,"runtime_mode":"kraft","docker_daemon_id":"daemon-r10","project":"r10-proj","repo_root":"${REPO_ROOT}","cluster_id":"AbCdEfGhIjKlMnOpQrStUv","initialized":true}
EOF
}

# KRF2_R10_1: Start vs Purge concurrency — purge rejected while start holds lifecycle lock
write_valid_r10_id
rm -f "${R10_DIR}/start_holding_lock"
: > "$R10_LOG"
MOCK_R10_SLOW_START=1 KIQ_DOCKER_BIN="${R10_DIR}/docker" KIQ_STATE_DIR="$R10_STATE" \
    KIQ_KRAFT_STORAGE_INSPECT_CMD="${R10_DIR}/inspect-r10" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r10-proj" PREFLIGHT_SKIP_HOST_PORT_BIND_TEST=true \
    "${REPO_ROOT}/scripts/start-cluster.sh" --core-only >/dev/null 2>&1 &
bg_start_pid=$!
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    [ -f "${R10_DIR}/start_holding_lock" ] && break
    sleep 0.2
done
r10_1_purge_rc=0
r10_1_purge_out=""
r10_1_purge_out="$(KIQ_DOCKER_BIN="${R10_DIR}/docker" KIQ_STATE_DIR="$R10_STATE" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r10-proj" \
    "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "r10-proj" 2>&1)" || r10_1_purge_rc=$?
wait "$bg_start_pid" || true
if [ -f "${R10_DIR}/start_holding_lock" ] && [ "$r10_1_purge_rc" -ne 0 ] && \
   printf "%s" "$r10_1_purge_out" | grep -q "lifecycle/initialization lock already held" && \
   ! grep -q "volume rm" "$R10_LOG" && \
   [ -f "${R10_STATE}/identities/daemon-r10/r10-proj.json" ] && \
   [ ! -e "${R10_STATE}/identities/daemon-r10/r10-proj.init.lock" ]; then
    pass_test "KRF2_R10_1" "Concurrent purge rejected while start holds KRaft lifecycle lock (zero destructive calls)"
else
    fail_test "KRF2_R10_1" "Start vs purge concurrency guard failed (purge_rc=${r10_1_purge_rc})"
fi

# KRF2_R10_2: Restart vs Down concurrency — down rejected while restart holds lifecycle lock
write_valid_r10_id
rm -f "${R10_DIR}/restart_holding_lock"
: > "$R10_LOG"
MOCK_R10_SLOW_RESTART=1 KIQ_DOCKER_BIN="${R10_DIR}/docker" KIQ_STATE_DIR="$R10_STATE" \
    KIQ_KRAFT_STORAGE_INSPECT_CMD="${R10_DIR}/inspect-r10" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r10-proj" PREFLIGHT_SKIP_HOST_PORT_BIND_TEST=true \
    "${REPO_ROOT}/scripts/stop-cluster.sh" restart --core-only >/dev/null 2>&1 &
bg_restart_pid=$!
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    [ -f "${R10_DIR}/restart_holding_lock" ] && break
    sleep 0.2
done
r10_2_down_rc=0
r10_2_down_out=""
r10_2_down_out="$(KIQ_DOCKER_BIN="${R10_DIR}/docker" KIQ_STATE_DIR="$R10_STATE" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r10-proj" \
    "${REPO_ROOT}/scripts/stop-cluster.sh" down 2>&1)" || r10_2_down_rc=$?
wait "$bg_restart_pid" || true
if [ -f "${R10_DIR}/restart_holding_lock" ] && [ "$r10_2_down_rc" -ne 0 ] && \
   printf "%s" "$r10_2_down_out" | grep -q "lifecycle/initialization lock already held" && \
   ! grep -q " down" "$R10_LOG" && \
   [ ! -e "${R10_STATE}/identities/daemon-r10/r10-proj.init.lock" ]; then
    pass_test "KRF2_R10_2" "Concurrent down rejected while restart holds KRaft lifecycle lock (zero down calls)"
else
    fail_test "KRF2_R10_2" "Restart vs down concurrency guard failed (down_rc=${r10_2_down_rc})"
fi

# KRF2_R10_3: Conflicting identity record (repo_root, daemon_id, project, runtime_mode) causes ZERO destructive operations
r10_3_ok=true
for bad_json in \
    '{"runtime_mode":"kraft","docker_daemon_id":"daemon-r10","project":"r10-proj","repo_root":"/other/checkout","cluster_id":"AbCdEfGhIjKlMnOpQrStUv"}' \
    '{"runtime_mode":"kraft","docker_daemon_id":"daemon-OTHER","project":"r10-proj","repo_root":"'"${REPO_ROOT}"'","cluster_id":"AbCdEfGhIjKlMnOpQrStUv"}' \
    '{"runtime_mode":"kraft","docker_daemon_id":"daemon-r10","project":"other-proj","repo_root":"'"${REPO_ROOT}"'","cluster_id":"AbCdEfGhIjKlMnOpQrStUv"}' \
    '{"runtime_mode":"zookeeper","docker_daemon_id":"daemon-r10","project":"r10-proj","repo_root":"'"${REPO_ROOT}"'","cluster_id":"AbCdEfGhIjKlMnOpQrStUv"}'; do
    printf "%s\n" "$bad_json" > "${R10_STATE}/identities/daemon-r10/r10-proj.json"
    : > "$R10_LOG"
    KIQ_DOCKER_BIN="${R10_DIR}/docker" KIQ_STATE_DIR="$R10_STATE" \
        KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r10-proj" \
        "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "r10-proj" >/dev/null 2>&1 && r10_3_ok=false
    grep -Eq " down|volume rm" "$R10_LOG" && r10_3_ok=false
    [ -f "${R10_STATE}/identities/daemon-r10/r10-proj.json" ] || r10_3_ok=false
done
if [ "$r10_3_ok" = "true" ]; then
    pass_test "KRF2_R10_3" "Conflicting persisted identity (checkout/daemon/project/mode) aborts purge with ZERO destructive operations"
else
    fail_test "KRF2_R10_3" "Conflicting identity record triggered destructive operations or was deleted"
fi

# KRF2_R10_4: Malformed/unreadable identity record or unverifiable daemon causes ZERO destructive operations
r10_4_ok=true
printf "{not valid json\n" > "${R10_STATE}/identities/daemon-r10/r10-proj.json"
: > "$R10_LOG"
KIQ_DOCKER_BIN="${R10_DIR}/docker" KIQ_STATE_DIR="$R10_STATE" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r10-proj" \
    "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "r10-proj" >/dev/null 2>&1 && r10_4_ok=false
grep -Eq " down|volume rm" "$R10_LOG" && r10_4_ok=false

write_valid_r10_id
chmod 000 "${R10_STATE}/identities/daemon-r10/r10-proj.json"
: > "$R10_LOG"
KIQ_DOCKER_BIN="${R10_DIR}/docker" KIQ_STATE_DIR="$R10_STATE" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r10-proj" \
    "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "r10-proj" >/dev/null 2>&1 && r10_4_ok=false
chmod 600 "${R10_STATE}/identities/daemon-r10/r10-proj.json"
grep -Eq " down|volume rm" "$R10_LOG" && r10_4_ok=false

: > "$R10_LOG"
MOCK_R10_DAEMON_FAIL=1 KIQ_DOCKER_BIN="${R10_DIR}/docker" KIQ_STATE_DIR="$R10_STATE" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r10-proj" \
    "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "r10-proj" >/dev/null 2>&1 && r10_4_ok=false
grep -Eq " down|volume rm" "$R10_LOG" && r10_4_ok=false
if [ "$r10_4_ok" = "true" ]; then
    pass_test "KRF2_R10_4" "Malformed JSON, unreadable identity file, and daemon-ID failure abort purge with ZERO destructive ops"
else
    fail_test "KRF2_R10_4" "Malformed/unreadable ownership evidence allowed destructive mutation"
fi

# KRF2_R10_5: Valid disposable KRaft cleanup deletes owned volumes, removes identity record, and releases lock cleanly
write_valid_r10_id
: > "$R10_LOG"
if KIQ_DOCKER_BIN="${R10_DIR}/docker" KIQ_STATE_DIR="$R10_STATE" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r10-proj" \
    "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "r10-proj" >/dev/null 2>&1 && \
   grep -q "volume rm r10-proj_kraft-controller-1-metadata" "$R10_LOG" && \
   [ ! -e "${R10_STATE}/identities/daemon-r10/r10-proj.json" ] && \
   [ ! -e "${R10_STATE}/identities/daemon-r10/r10-proj.init.lock" ]; then
    pass_test "KRF2_R10_5" "Valid disposable KRaft purge removes owned volumes, identity record, and lifecycle lock cleanly"
else
    fail_test "KRF2_R10_5" "Valid KRaft purge failed or left residual state"
fi

# KRF2_R10_6: Stale lock from interrupted init is never auto-deleted, prints safe recovery guidance, and manual removal restores purge
write_valid_r10_id
stale_lock="${R10_STATE}/identities/daemon-r10/r10-proj.init.lock"
printf '{"project":"r10-proj","docker_daemon_id":"daemon-r10","operation":"init","pid":999999,"owner_token":"stale-tok"}\n' > "$stale_lock"
r10_6_rc=0
r10_6_out=""
r10_6_out="$(KIQ_DOCKER_BIN="${R10_DIR}/docker" KIQ_STATE_DIR="$R10_STATE" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r10-proj" \
    "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "r10-proj" 2>&1)" || r10_6_rc=$?
if [ "$r10_6_rc" -ne 0 ] && [ -f "$stale_lock" ] && \
   printf "%s" "$r10_6_out" | grep -q "Safe stale-lock recovery" && \
   rm -f "$stale_lock" && \
   KIQ_DOCKER_BIN="${R10_DIR}/docker" KIQ_STATE_DIR="$R10_STATE" \
       KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r10-proj" \
       "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "r10-proj" >/dev/null 2>&1 && \
   [ ! -e "${R10_STATE}/identities/daemon-r10/r10-proj.json" ]; then
    pass_test "KRF2_R10_6" "Stale lock preserved with explicit manual recovery instructions; manual removal allows clean purge"
else
    fail_test "KRF2_R10_6" "Stale-lock preservation or manual recovery contract failed (rc=${r10_6_rc})"
fi

# KRF2_R10_7: Nested restart -> start lock re-entrancy succeeds; forged owner token is rejected
write_valid_r10_id
r10_7_ok=true
KIQ_DOCKER_BIN="${R10_DIR}/docker" KIQ_STATE_DIR="$R10_STATE" \
    KIQ_KRAFT_STORAGE_INSPECT_CMD="${R10_DIR}/inspect-r10" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r10-proj" PREFLIGHT_SKIP_HOST_PORT_BIND_TEST=true \
    "${REPO_ROOT}/scripts/stop-cluster.sh" restart --core-only >/dev/null 2>&1 || r10_7_ok=false
[ ! -e "${R10_STATE}/identities/daemon-r10/r10-proj.init.lock" ] || r10_7_ok=false
# Verify forged KIQ_KRAFT_LOCK_OWNER_TOKEN cannot re-enter an active lock
printf '{"project":"r10-proj","docker_daemon_id":"daemon-r10","operation":"start","pid":77777,"owner_token":"real-tok"}\n' > "$stale_lock"
KIQ_KRAFT_LOCK_HELD_FILE="$stale_lock" KIQ_KRAFT_LOCK_OWNER_TOKEN="forged-tok" \
    KIQ_DOCKER_BIN="${R10_DIR}/docker" KIQ_STATE_DIR="$R10_STATE" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r10-proj" \
    "${REPO_ROOT}/scripts/stop-cluster.sh" stop >/dev/null 2>&1 && r10_7_ok=false
[ -f "$stale_lock" ] || r10_7_ok=false
rm -f "$stale_lock"
if [ "$r10_7_ok" = "true" ]; then
    pass_test "KRF2_R10_7" "Nested restart->start re-enters parent lock cleanly while forged owner token is rejected"
else
    fail_test "KRF2_R10_7" "Nested lifecycle lock re-entrancy or token validation failed"
fi

# KRF2_R10_8: Lock-release failure (tampered owner_token) is reported explicitly as PARTIAL PURGE FAILURE (exit 1)
write_valid_r10_id
r10_8_rc=0
r10_8_out=""
r10_8_out="$(MOCK_R10_TAMPER_LOCK_ON_RM=1 KIQ_DOCKER_BIN="${R10_DIR}/docker" KIQ_STATE_DIR="$R10_STATE" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r10-proj" \
    "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "r10-proj" 2>&1)" || r10_8_rc=$?
rm -f "${R10_STATE}/identities/daemon-r10/r10-proj.init.lock"
if [ "$r10_8_rc" -eq 1 ] && printf "%s" "$r10_8_out" | grep -q "lifecycle lock release failed"; then
    pass_test "KRF2_R10_8" "Lock-release ownership mismatch / failure is propagated explicitly as exit 1"
else
    fail_test "KRF2_R10_8" "Lock-release failure was suppressed (rc=${r10_8_rc})"
fi

# ==============================================================================
# R11 — Marker Persistence and Ordered Restart Failures (6 tests)
# ==============================================================================
R11_DIR="${TMP_BASE}/r11"
mkdir -p "$R11_DIR"

# KRF2_R11_1: Existing valid meta.properties with marker write failure fails closed (exit 1)
R11_DATA1="${R11_DIR}/data1"
R11_RODIR="${R11_DIR}/ro_marker_dir"
mkdir -p "$R11_DATA1" "$R11_RODIR"
printf "version=1\ncluster.id=AbCdEfGhIjKlMnOpQrStUv\nnode.id=101\n" > "${R11_DATA1}/meta.properties"
chmod 500 "$R11_RODIR"
r11_1_rc=0
r11_1_out=""
r11_1_out="$(CLUSTER_ID="AbCdEfGhIjKlMnOpQrStUv" KAFKA_NODE_ID=101 \
    KAFKA_LOG_DIRS="$R11_DATA1" KIQ_KRAFT_FORMAT_MARKER="${R11_RODIR}/marker.once" \
    KIQ_KRAFT_ALLOW_INITIAL_FORMAT=true \
    "${REPO_ROOT}/config/kraft/guarded-entrypoint.sh" sh -c 'echo SHOULD_NOT_RUN' 2>&1)" || r11_1_rc=$?
chmod 700 "$R11_RODIR"
if [ "$r11_1_rc" -eq 1 ] && \
   ! printf "%s" "$r11_1_out" | grep -q "SHOULD_NOT_RUN" && \
   printf "%s" "$r11_1_out" | grep -q "Failed to persist container-local restart guard marker"; then
    pass_test "KRF2_R11_1" "Initialized node with valid meta.properties fails closed (exit 1) when restart marker write fails"
else
    fail_test "KRF2_R11_1" "Marker write failure on initialized node was ignored (rc=${r11_1_rc})"
fi

# KRF2_R11_2: Missing meta.properties after initialized container restart refuses auto-format
R11_DATA2="${R11_DIR}/data2"
R11_MK2="${R11_DIR}/marker2.once"
mkdir -p "$R11_DATA2"
printf "version=1\ncluster.id=AbCdEfGhIjKlMnOpQrStUv\nnode.id=1\n" > "${R11_DATA2}/meta.properties"
# First start succeeds and persists marker
CLUSTER_ID="AbCdEfGhIjKlMnOpQrStUv" KAFKA_NODE_ID=1 \
    KAFKA_LOG_DIRS="$R11_DATA2" KIQ_KRAFT_FORMAT_MARKER="$R11_MK2" \
    KIQ_KRAFT_ALLOW_INITIAL_FORMAT=true \
    "${REPO_ROOT}/config/kraft/guarded-entrypoint.sh" sh -c 'exit 0' >/dev/null 2>&1
# Now simulate volume/meta loss and automatic container restart (even with ALLOW_INITIAL_FORMAT=true)
rm -f "${R11_DATA2}/meta.properties"
r11_2_rc=0
r11_2_out=""
r11_2_out="$(CLUSTER_ID="AbCdEfGhIjKlMnOpQrStUv" KAFKA_NODE_ID=1 \
    KAFKA_LOG_DIRS="$R11_DATA2" KIQ_KRAFT_FORMAT_MARKER="$R11_MK2" \
    KIQ_KRAFT_ALLOW_INITIAL_FORMAT=true \
    "${REPO_ROOT}/config/kraft/guarded-entrypoint.sh" sh -c 'echo SHOULD_NOT_FORMAT' 2>&1)" || r11_2_rc=$?
if [ "$r11_2_rc" -eq 1 ] && [ -f "$R11_MK2" ] && \
   ! printf "%s" "$r11_2_out" | grep -q "SHOULD_NOT_FORMAT" && \
   printf "%s" "$r11_2_out" | grep -q "Automatic restart protection triggered"; then
    pass_test "KRF2_R11_2" "Missing meta.properties after initialized container restart blocked by persisted marker (exit 1)"
else
    fail_test "KRF2_R11_2" "Automatic restart after metadata loss was not blocked (rc=${r11_2_rc})"
fi

# Mock Docker harness for R11_3..R11_6 ordered shutdown & restart checks
R11_BIN="${R11_DIR}/bin"
R11_STATE="${R11_DIR}/state"
R11_LOG="${R11_DIR}/docker.log"
mkdir -p "${R11_STATE}/identities/daemon-r11"
cat > "${R11_STATE}/identities/daemon-r11/r11-proj.json" <<EOF
{"schema_version":1,"runtime_mode":"kraft","docker_daemon_id":"daemon-r11","project":"r11-proj","repo_root":"${REPO_ROOT}","cluster_id":"AbCdEfGhIjKlMnOpQrStUv","initialized":true}
EOF

make_mock_bin "$R11_BIN" "docker" '
printf "%s\n" "$*" >> "'"${R11_LOG}"'"
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.30.0"; exit 0; fi
if [ "$1" = "context" ] && [ "$2" = "show" ]; then echo "desktop-linux"; exit 0; fi
if [ "$1" = "context" ] && [ "$2" = "inspect" ]; then echo "unix:///var/run/docker.sock"; exit 0; fi
if [ "$1" = "info" ]; then
    [[ "$*" == *"{{.ID}}"* ]] && { echo "daemon-r11"; exit 0; }
    echo "linux|aarch64|8|17179869184|/var/lib/docker|overlay2|Docker Desktop"
    exit 0
fi
if [ "$1" = "image" ] && [ "$2" = "inspect" ]; then exit 0; fi
if [ "$1" = "run" ] && [[ "$*" == *"--entrypoint df"* ]]; then
    printf "Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/vda1 104857600 10485760 94371840 10%% /var/lib/kafka/data\n"
    exit 0
fi
if [ "$1" = "network" ] && [ "$2" = "ls" ]; then exit 0; fi
if [ "$1" = "volume" ] && [ "$2" = "ls" ]; then
    for k in kraft-controller-1-metadata kraft-controller-2-metadata kraft-controller-3-metadata kraft-broker-1-data kraft-broker-2-data kraft-broker-3-data; do
        echo "r11-proj_${k}"
    done
    exit 0
fi
if [ "$1" = "volume" ] && [ "$2" = "inspect" ]; then
    vol="${@: -1}"
    vk="${vol#r11-proj_}"
    fmt="$4"
    [[ "$fmt" == *"|"* ]] && echo "r11-proj|${vk}|'"${REPO_ROOT}"'|kraft" || echo "'"${REPO_ROOT}"'"
    exit 0
fi
if [ "$1" = "ps" ]; then
    for a in "$@"; do
        if [[ "$a" == *"com.kiq.runtime"* ]]; then
            echo "c1|'"${REPO_ROOT}"'|kafka-controller-1|kraft|'"${REPO_ROOT}"'/docker-compose.kraft.yml"
            exit 0
        fi
        if [[ "$a" == *"{{.Label \"com.docker.compose.service\"}}|{{.State}}"* ]]; then
            if [ "${MOCK_R11_WITH_AUX:-0}" = "1" ]; then
                printf "kafka-ui|running|Up 10s|u1\n"
                printf "jmx-exporter|running|Up 10s|j1\n"
            fi
            printf "kafka-controller-1|running|Up 10s (healthy)|c1\n"
            printf "kafka-controller-2|running|Up 10s (healthy)|c2\n"
            printf "kafka-controller-3|running|Up 10s (healthy)|c3\n"
            printf "kafka-1|running|Up 10s (healthy)|b1\n"
            printf "kafka-2|running|Up 10s (healthy)|b2\n"
            printf "kafka-3|running|Up 10s (healthy)|b3\n"
            exit 0
        fi
    done
    echo "c1"
    exit 0
fi
if [ "$1" = "compose" ]; then
    case "$*" in
        *" stop kafka-1"*)
            if [ "${MOCK_R11_STOP_MODE:-ok}" = "broker_timeout" ]; then
                echo "broker-2 hung draining partitions" >&2
                exit 124
            elif [ "${MOCK_R11_STOP_MODE:-ok}" = "broker_fail" ]; then
                echo "daemon refused stop kafka-2" >&2
                exit 1
            fi
            exit 0 ;;
        *" stop kafka-controller-1"*)
            if [ "${MOCK_R11_STOP_MODE:-ok}" = "controller_fail" ]; then
                echo "controller-2 stop failed" >&2
                exit 1
            fi
            exit 0 ;;
        *"config --quiet"*|*" stop "*|*" up -d "*) exit 0 ;;
        *"kafka-metadata-quorum"*"describe --status"*)
            printf "ClusterId: AbCdEfGhIjKlMnOpQrStUv\nLeaderId: 101\nLeaderEpoch: 2\nHighWatermark: 10\nMaxFollowerLag: 0\nMaxFollowerLagTimeMs: 0\nCurrentVoters: [101, 102, 103]\n"
            exit 0 ;;
        *"kafka-metadata-quorum"*"describe --replication"*)
            printf "NodeId DirectoryId LogEndOffset Lag LastFetchTimestamp LastCaughtUpTimestamp Status\n"
            printf "101 d1 10 0 1731400000000 1731400000000 Leader\n"
            printf "102 d2 10 0 1731400000000 1731400000000 Follower\n"
            printf "103 d3 10 0 1731400000000 1731400000000 Follower\n"
            exit 0 ;;
        *"kafka-broker-api-versions"*)
            printf "kafka-1:19092 (id: 1 rack: rack-1) -> (ApiVersion)\nkafka-2:19093 (id: 2 rack: rack-2) -> (ApiVersion)\nkafka-3:19094 (id: 3 rack: rack-3) -> (ApiVersion)\n"
            exit 0 ;;
        *"kafka-cluster cluster-id"*) printf "Cluster ID: AbCdEfGhIjKlMnOpQrStUv\n"; exit 0 ;;
        *"kafka-topics"*"--list"*|*"--create"*|*"--delete"*|*"--under-"*|*"--unavailable-"*) exit 0 ;;
        *"kafka-topics"*"--describe"*)
            t_name="$(echo "$*" | awk "{for(i=1;i<=NF;i++) if(\$i==\"--topic\"){print \$(i+1); exit}}")"
            printf "Topic: %s TopicId: x PartitionCount: 3 ReplicationFactor: 3 Configs: min.insync.replicas=2\n" "$t_name"
            printf "Topic: %s Partition: 0 Leader: 1 Replicas: 1,2,3 Isr: 1,2,3\n" "$t_name"
            printf "Topic: %s Partition: 1 Leader: 2 Replicas: 2,3,1 Isr: 2,3,1\n" "$t_name"
            printf "Topic: %s Partition: 2 Leader: 3 Replicas: 3,1,2 Isr: 3,1,2\n" "$t_name"
            exit 0 ;;
        *"kafka-console-producer"*) cat > "'"${R11_DIR}"'/last_msg"; exit 0 ;;
        *"kafka-console-consumer"*) cat "'"${R11_DIR}"'/last_msg"; exit 0 ;;
        *"kafka-consumer-groups"*) exit 0 ;;
        *"df -Ph"*) printf "Filesystem Size Used Avail Use%% Mounted on\n/dev/vda1 100G 10G 90G 10%% /var/lib/kafka/data\n"; exit 0 ;;
    esac
fi
exit 0
'

# KRF2_R11_3: Broker stop timeout (124) and failure (1) abort BEFORE controller stop & start-cluster.sh
: > "$R11_LOG"
r11_3_rc=0
r11_3_out=""
r11_3_out="$(MOCK_R11_STOP_MODE=broker_timeout KIQ_DOCKER_BIN="${R11_BIN}/docker" KIQ_STATE_DIR="$R11_STATE" \
    KIQ_KRAFT_STORAGE_INSPECT_CMD="${R10_DIR}/inspect-r10" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r11-proj" \
    "${REPO_ROOT}/scripts/stop-cluster.sh" restart 2>&1)" || r11_3_rc=$?
if [ "$r11_3_rc" -eq 124 ] && \
   printf "%s" "$r11_3_out" | grep -q "stage 'broker_stop'" && \
   printf "%s" "$r11_3_out" | grep -q "broker-2 hung draining partitions" && \
   ! grep -q "stop kafka-controller-1" "$R11_LOG" && \
   ! grep -q "up -d" "$R11_LOG"; then
    pass_test "KRF2_R11_3" "Broker stop timeout (124) aborts ordered restart before controllers & start, preserving diagnostics"
else
    fail_test "KRF2_R11_3" "Broker stop timeout was suppressed or proceeded to controllers (rc=${r11_3_rc})"
fi

# KRF2_R11_4: Controller stop failure aborts BEFORE start-cluster.sh and preserves diagnostics
: > "$R11_LOG"
r11_4_rc=0
r11_4_out=""
r11_4_out="$(MOCK_R11_STOP_MODE=controller_fail KIQ_DOCKER_BIN="${R11_BIN}/docker" KIQ_STATE_DIR="$R11_STATE" \
    KIQ_KRAFT_STORAGE_INSPECT_CMD="${R10_DIR}/inspect-r10" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r11-proj" \
    "${REPO_ROOT}/scripts/stop-cluster.sh" restart 2>&1)" || r11_4_rc=$?
if [ "$r11_4_rc" -eq 1 ] && \
   printf "%s" "$r11_4_out" | grep -q "stage 'controller_stop'" && \
   printf "%s" "$r11_4_out" | grep -q "controller-2 stop failed" && \
   grep -q "stop kafka-1 kafka-2 kafka-3" "$R11_LOG" && \
   ! grep -q "up -d" "$R11_LOG"; then
    pass_test "KRF2_R11_4" "Controller stop failure (exit 1) aborts restart before start-cluster.sh and preserves diagnostics"
else
    fail_test "KRF2_R11_4" "Controller stop failure was suppressed or proceeded to start (rc=${r11_4_rc})"
fi

# KRF2_R11_5: Successful ordered restart stops aux -> brokers -> controllers strictly in sequence, then starts
: > "$R11_LOG"
if MOCK_R11_WITH_AUX=1 MOCK_R11_STOP_MODE=ok KIQ_DOCKER_BIN="${R11_BIN}/docker" KIQ_STATE_DIR="$R11_STATE" \
    KIQ_KRAFT_STORAGE_INSPECT_CMD="${R10_DIR}/inspect-r10" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r11-proj" PREFLIGHT_SKIP_HOST_PORT_BIND_TEST=true \
    "${REPO_ROOT}/scripts/stop-cluster.sh" restart >/dev/null 2>&1; then
    aux_ln="$(grep -n "stop kafka-ui jmx-exporter" "$R11_LOG" | head -n 1 | cut -d: -f1 || echo 0)"
    brk_ln="$(grep -n "stop kafka-1 kafka-2 kafka-3" "$R11_LOG" | head -n 1 | cut -d: -f1 || echo 0)"
    ctl_ln="$(grep -n "stop kafka-controller-1 kafka-controller-2 kafka-controller-3" "$R11_LOG" | head -n 1 | cut -d: -f1 || echo 0)"
    up_ln="$(grep -n "up -d kafka-controller-1" "$R11_LOG" | head -n 1 | cut -d: -f1 || echo 0)"
    if [ "$aux_ln" -gt 0 ] && [ "$brk_ln" -gt "$aux_ln" ] && [ "$ctl_ln" -gt "$brk_ln" ] && [ "$up_ln" -gt "$ctl_ln" ]; then
        pass_test "KRF2_R11_5" "Successful ordered restart executed aux -> brokers -> controllers -> guarded start cleanly"
    else
        fail_test "KRF2_R11_5" "Ordered restart sequence wrong (aux=${aux_ln} brk=${brk_ln} ctl=${ctl_ln} up=${up_ln})"
    fi
else
    fail_test "KRF2_R11_5" "Ordered restart with auxiliary services failed"
fi

# KRF2_R11_6: Core-only deployment (never started aux) stops and restarts without passing aux services to stop
: > "$R11_LOG"
if MOCK_R11_WITH_AUX=0 MOCK_R11_STOP_MODE=ok KIQ_DOCKER_BIN="${R11_BIN}/docker" KIQ_STATE_DIR="$R11_STATE" \
    KIQ_KRAFT_STORAGE_INSPECT_CMD="${R10_DIR}/inspect-r10" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r11-proj" PREFLIGHT_SKIP_HOST_PORT_BIND_TEST=true \
    "${REPO_ROOT}/scripts/stop-cluster.sh" restart --core-only >/dev/null 2>&1 && \
   ! grep -q "stop.*kafka-ui" "$R11_LOG" && \
   ! grep -q "stop.*jmx-exporter" "$R11_LOG" && \
   ! grep -q "up -d kafka-ui" "$R11_LOG" && \
   grep -q "stop kafka-1 kafka-2 kafka-3" "$R11_LOG" && \
   grep -q "stop kafka-controller-1 kafka-controller-2 kafka-controller-3" "$R11_LOG"; then
    pass_test "KRF2_R11_6" "Core-only deployment restarts cleanly without touching never-started auxiliary services"
else
    fail_test "KRF2_R11_6" "Core-only restart attempted to stop/start auxiliary services or failed"
fi

# ==============================================================================
# R12 — Exact Consumer Offset Qualification (5 tests)
# ==============================================================================
# Load the exact parse_group_committed_offsets function directly from run_kraft_integration_tests.sh
R12_HELPER="${TMP_BASE}/r12_parse_helper.sh"
sed -n '/^# KIQ_R12_OFFSET_PARSER_START$/,/^# KIQ_R12_OFFSET_PARSER_END$/p' "${REPO_ROOT}/tests/integration/run_kraft_integration_tests.sh" > "$R12_HELPER"
bash -n "$R12_HELPER"
# shellcheck source=/dev/null
. "$R12_HELPER"

# KRF2_R12_1: Identical multi-partition mappings pass exact canonical comparison
desc_pre=$'GROUP TOPIC PARTITION CURRENT-OFFSET LOG-END-OFFSET LAG\ncg1 t1 0 1 1 0\ncg1 t1 1 0 0 0\ncg1 t1 2 0 0 0\n'
desc_post=$'GROUP TOPIC PARTITION CURRENT-OFFSET LOG-END-OFFSET LAG\ncg1 t1 2 0 0 0\ncg1 t1 0 1 1 0\ncg1 t1 1 0 0 0\n'
m_pre="$(parse_group_committed_offsets "$desc_pre" "cg1" "t1" 2>/dev/null || echo "")"
m_post="$(parse_group_committed_offsets "$desc_post" "cg1" "t1" 2>/dev/null || echo "")"
if [ -n "$m_pre" ] && [ "$m_pre" = "$m_post" ] && \
   [ "$m_pre" = '{"group":"cg1","offsets":{"0":1,"1":0,"2":0},"topic":"t1"}' ]; then
    pass_test "KRF2_R12_1" "Identical multi-partition consumer offset mappings produce exact canonical match"
else
    fail_test "KRF2_R12_1" "Identical mapping comparison failed (pre=${m_pre}, post=${m_post})"
fi

# KRF2_R12_2: Different mappings with identical aggregate sum (sum=1 vs sum=1) FAIL exact comparison
desc_sum_a=$'GROUP TOPIC PARTITION CURRENT-OFFSET LOG-END-OFFSET LAG\ncg1 t1 0 1 1 0\ncg1 t1 1 0 0 0\n'
desc_sum_b=$'GROUP TOPIC PARTITION CURRENT-OFFSET LOG-END-OFFSET LAG\ncg1 t1 0 0 0 0\ncg1 t1 1 1 1 0\n'
m_a="$(parse_group_committed_offsets "$desc_sum_a" "cg1" "t1" 2>/dev/null || echo "")"
m_b="$(parse_group_committed_offsets "$desc_sum_b" "cg1" "t1" 2>/dev/null || echo "")"
if [ -n "$m_a" ] && [ -n "$m_b" ] && [ "$m_a" != "$m_b" ]; then
    pass_test "KRF2_R12_2" "Swapped partition offsets with identical sum (${m_a} != ${m_b}) detected as mismatch"
else
    fail_test "KRF2_R12_2" "Different mappings with identical sum were not distinguished"
fi

# KRF2_R12_3: Missing committed partition or reset to '-' fails validation/comparison
desc_missing=$'GROUP TOPIC PARTITION CURRENT-OFFSET LOG-END-OFFSET LAG\ncg1 t1 1 0 0 0\n'
desc_uncommitted=$'GROUP TOPIC PARTITION CURRENT-OFFSET LOG-END-OFFSET LAG\ncg1 t1 0 - 1 -\ncg1 t1 1 0 0 0\n'
r12_3_ok=true
parse_group_committed_offsets "$desc_missing" "cg1" "t1" >/dev/null 2>&1 && r12_3_ok=false
parse_group_committed_offsets "$desc_uncommitted" "cg1" "t1" >/dev/null 2>&1 && r12_3_ok=false
if [ "$r12_3_ok" = "true" ]; then
    pass_test "KRF2_R12_3" "Missing committed partition and uncommitted '-' offset both fail closed"
else
    fail_test "KRF2_R12_3" "Missing/uncommitted partition was accepted"
fi

# KRF2_R12_4: Duplicate partition, non-numeric partition, invalid offset, wrong group, and CLI error rejected
r12_4_ok=true
desc_dup=$'GROUP TOPIC PARTITION CURRENT-OFFSET LOG-END-OFFSET LAG\ncg1 t1 0 1 1 0\ncg1 t1 0 1 1 0\n'
desc_badpart=$'GROUP TOPIC PARTITION CURRENT-OFFSET LOG-END-OFFSET LAG\ncg1 t1 p0 1 1 0\n'
desc_badoff=$'GROUP TOPIC PARTITION CURRENT-OFFSET LOG-END-OFFSET LAG\ncg1 t1 0 NaN 1 0\n'
desc_neg=$'GROUP TOPIC PARTITION CURRENT-OFFSET LOG-END-OFFSET LAG\ncg1 t1 0 -2 1 0\n'
desc_badgrp=$'GROUP TOPIC PARTITION CURRENT-OFFSET LOG-END-OFFSET LAG\nother_cg t1 0 1 1 0\n'
desc_clierr=$'Error: Executing consumer group command failed due to timeout\n'
for bad_desc in "$desc_dup" "$desc_badpart" "$desc_badoff" "$desc_neg" "$desc_badgrp" "$desc_clierr"; do
    parse_group_committed_offsets "$bad_desc" "cg1" "t1" >/dev/null 2>&1 && r12_4_ok=false
done
if [ "$r12_4_ok" = "true" ]; then
    pass_test "KRF2_R12_4" "Duplicate rows, invalid partition/offset, wrong group, and CLI error output all rejected"
else
    fail_test "KRF2_R12_4" "Invalid or duplicated consumer-group output was accepted"
fi

# KRF2_R12_5: End-to-end negative check in mocked run_kraft_integration_tests.sh:
# Pre-down returns (0->1, 1->0) and post-up returns (0->0, 1->1) — SAME SUM (1), DIFFERENT MAPPING -> KI10 MUST FAIL!
R12_DIR="${TMP_BASE}/r12_e2e"
R12_ST="${TMP_BASE}/r12_e2e_st"
R12_KIQ="${TMP_BASE}/r12_kiq_state"
mkdir -p "$R12_ST/manifests" "$R12_ST/evidence"
make_mock_bin "$R12_DIR" "uuid-r12" 'echo "AbCdEfGhIjKlMnOpQrStUv"'
make_mock_bin "$R12_DIR" "inspect-r12" '
vol="$1"
case "$vol" in
    *_kraft-controller-1-metadata) nid=101 ;;
    *_kraft-controller-2-metadata) nid=102 ;;
    *_kraft-controller-3-metadata) nid=103 ;;
    *_kraft-broker-1-data) nid=1 ;;
    *_kraft-broker-2-data) nid=2 ;;
    *_kraft-broker-3-data) nid=3 ;;
esac
if [ -f "'"${R12_ST}"'/vols_formatted" ]; then
    printf "FORMATTED|AbCdEfGhIjKlMnOpQrStUv|%s|1\n" "$nid"
else
    echo "EMPTY"
fi
'
make_mock_bin "$R12_DIR" "docker" '
STATE="'"${R12_ST}"'"
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.30.0"; exit 0; fi
if [ "$1" = "version" ]; then echo "Docker Client=29 Server=29 Arch=arm64"; exit 0; fi
if [ "$1" = "context" ] && [ "$2" = "show" ]; then echo "desktop-linux"; exit 0; fi
if [ "$1" = "context" ] && [ "$2" = "inspect" ]; then echo "unix:///var/run/docker.sock"; exit 0; fi
if [ "$1" = "info" ]; then
    [[ "$*" == *"{{.ID}}"* ]] && { echo "daemon-r12"; exit 0; }
    echo "linux|aarch64|8|17179869184|/var/lib/docker|overlay2|Docker Desktop"
    exit 0
fi
if [ "$1" = "image" ] && [ "$2" = "inspect" ]; then
    [[ "$3" == *"kafka-ui"* ]] && exit 1
    exit 0
fi
if [ "$1" = "manifest" ]; then exit 1; fi
if [ "$1" = "stats" ]; then echo "1.0%|256MiB / 1GiB"; exit 0; fi
if [ "$1" = "inspect" ]; then
    cid="$2"
    if [[ "$cid" == ctrl-* ]]; then
        echo "[{\"HostConfig\":{\"Memory\":1073741824,\"NanoCpus\":1000000000},\"Config\":{\"Env\":[\"KAFKA_HEAP_OPTS=-Xmx512M -Xms512M\"]}}]"
    else
        echo "[{\"HostConfig\":{\"Memory\":2147483648,\"NanoCpus\":2000000000},\"Config\":{\"Env\":[\"KAFKA_HEAP_OPTS=-Xmx1G -Xms1G\"]}}]"
    fi
    exit 0
fi
if [ "$1" = "run" ]; then
    case "$*" in
        *"--entrypoint df"*)
            printf "Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/vda1 104857600 10485760 94371840 10%% /var/lib/kafka/data\n"; exit 0 ;;
        *"kafka-clients-"*) exit 0 ;;
        *"KraftTxProbe.java"*)
            echo "{\"partition\": 0, \"committed_offset\": 0, \"aborted_offset\": 1, \"sentinel_offset\": 2, \"uncommitted_saw_aborted\": true, \"committed_visible\": true, \"sentinel_visible\": true, \"aborted_visible_read_committed\": false}"
            exit 0 ;;
        *"kafka-broker-api-versions"*)
            [[ "$*" == *"19999"* ]] && { echo "Connection refused" >&2; exit 1; }
            printf "kafka-1:19092 (id: 1 rack: rack-1) -> (ApiVersion)\nkafka-2:19093 (id: 2 rack: rack-2) -> (ApiVersion)\nkafka-3:19094 (id: 3 rack: rack-3) -> (ApiVersion)\n"; exit 0 ;;
        *"kafka-cluster cluster-id"*) printf "Cluster ID: AbCdEfGhIjKlMnOpQrStUv\n"; exit 0 ;;
        *"kafka-topics"*"--list"*|*"--create"*|*"--delete"*) exit 0 ;;
        *"kafka-topics"*"--describe"*)
            t_name="$(echo "$*" | awk "{for(i=1;i<=NF;i++) if(\$i==\"--topic\"){print \$(i+1); exit}}")"
            printf "Topic: %s TopicId: x PartitionCount: 3 ReplicationFactor: 3 Configs: min.insync.replicas=2\n" "$t_name"
            printf "Topic: %s Partition: 0 Leader: 1 Replicas: 1,2,3 Isr: 1,2,3\n" "$t_name"
            printf "Topic: %s Partition: 1 Leader: 2 Replicas: 2,3,1 Isr: 2,3,1\n" "$t_name"
            printf "Topic: %s Partition: 2 Leader: 3 Replicas: 3,1,2 Isr: 3,1,2\n" "$t_name"
            exit 0 ;;
        *"kafka-console-producer"*) cat > "${STATE}/last_probe_msg"; exit 0 ;;
        *"kafka-console-consumer"*) cat "${STATE}/last_probe_msg"; exit 0 ;;
    esac
    exit 0
fi
if [ "$1" = "network" ] && [ "$2" = "ls" ]; then
    [ -f "${STATE}/started" ] && echo "kiq-pr02-it-runr12_kafka-network"
    exit 0
fi
if [ "$1" = "network" ] && [ "$2" = "inspect" ]; then
    echo "kiq-pr02-it-runr12|'"${REPO_ROOT}"'"
    exit 0
fi
if [ "$1" = "volume" ] && [ "$2" = "ls" ]; then
    echo "unrelated_user_volume"
    if [ -f "${STATE}/vols_created" ] && [ ! -f "${STATE}/vols_purged" ]; then
        for k in kraft-controller-1-metadata kraft-controller-2-metadata kraft-controller-3-metadata kraft-broker-1-data kraft-broker-2-data kraft-broker-3-data; do
            echo "kiq-pr02-it-runr12_${k}"
        done
    fi
    exit 0
fi
if [ "$1" = "volume" ] && [ "$2" = "inspect" ]; then
    vol="${@: -1}"
    vk="${vol#kiq-pr02-it-runr12_}"
    fmt="$4"
    [[ "$fmt" == *"|"* ]] && echo "kiq-pr02-it-runr12|${vk}|'"${REPO_ROOT}"'|kraft" || echo "'"${REPO_ROOT}"'"
    exit 0
fi
if [ "$1" = "volume" ] && [ "$2" = "rm" ]; then touch "${STATE}/vols_purged"; exit 0; fi
if [ "$1" = "ps" ]; then
    for a in "$@"; do
        if [[ "$a" == volume=* ]]; then exit 0; fi
        if [[ "$a" == *"com.kiq.runtime"* ]]; then
            [ -f "${STATE}/started" ] && echo "ctrl-1|'"${REPO_ROOT}"'|kafka-controller-1|kraft|'"${REPO_ROOT}"'/docker-compose.kraft.yml"
            exit 0
        fi
        if [[ "$a" == *"{{.Label \"com.docker.compose.service\"}}|{{.State}}"* ]]; then
            [ ! -f "${STATE}/started" ] && exit 0
            printf "kafka-controller-1|running|Up 10s (healthy)|ctrl-1\n"
            printf "kafka-controller-2|running|Up 10s (healthy)|ctrl-2\n"
            printf "kafka-controller-3|running|Up 10s (healthy)|ctrl-3\n"
            printf "kafka-1|running|Up 10s (healthy)|brk-1\n"
            printf "kafka-2|running|Up 10s (healthy)|brk-2\n"
            printf "kafka-3|running|Up 10s (healthy)|brk-3\n"
            exit 0
        fi
    done
    [ -f "${STATE}/started" ] && printf "ctrl-1\nctrl-2\nctrl-3\nbrk-1\nbrk-2\nbrk-3\n"
    exit 0
fi
if [ "$1" = "compose" ]; then
    case "$*" in
        *"config --format json"*)
            echo "{\"volumes\":{\"kraft-controller-1-metadata\":{},\"kraft-controller-2-metadata\":{},\"kraft-controller-3-metadata\":{},\"kraft-broker-1-data\":{},\"kraft-broker-2-data\":{},\"kraft-broker-3-data\":{}}}"
            exit 0 ;;
        *"config --quiet"*) exit 0 ;;
        *" up -d kafka-controller-1"*) touch "${STATE}/started" "${STATE}/vols_created" "${STATE}/vols_formatted"; exit 0 ;;
        *" up -d "*) exit 0 ;;
        *" down"*) touch "${STATE}/saw_down"; exit 0 ;;
        *" stop "*) exit 0 ;;
        *"kafka-metadata-quorum"*"describe --status"*)
            printf "ClusterId: AbCdEfGhIjKlMnOpQrStUv\nLeaderId: 101\nLeaderEpoch: 3\nHighWatermark: 42\nMaxFollowerLag: 0\nMaxFollowerLagTimeMs: 0\nCurrentVoters: [101, 102, 103]\n"; exit 0 ;;
        *"kafka-metadata-quorum"*"describe --replication"*)
            printf "NodeId DirectoryId LogEndOffset Lag LastFetchTimestamp LastCaughtUpTimestamp Status\n"
            printf "101 d1 42 0 1731400000000 1731400000000 Leader\n"
            printf "102 d2 42 0 1731400000000 1731400000000 Follower\n"
            printf "103 d3 42 0 1731400000000 1731400000000 Follower\n"; exit 0 ;;
        *"kafka-broker-api-versions"*)
            printf "kafka-1:19092 (id: 1 rack: rack-1) -> (ApiVersion)\nkafka-2:19093 (id: 2 rack: rack-2) -> (ApiVersion)\nkafka-3:19094 (id: 3 rack: rack-3) -> (ApiVersion)\n"; exit 0 ;;
        *"kafka-cluster cluster-id"*) printf "Cluster ID: AbCdEfGhIjKlMnOpQrStUv\n"; exit 0 ;;
        *"kafka-topics"*"--list"*)
            [ -f "${STATE}/topics_created" ] && printf "high-throughput-events\nmedium-throughput-events\nlow-latency-commands\naudit-logs\nuser-state-changelog\n"
            exit 0 ;;
        *"kafka-topics"*"--create"*) [[ "$*" == *"high-throughput-events"* ]] && touch "${STATE}/topics_created"; exit 0 ;;
        *"kafka-topics"*"--describe"*"--under-"*|*"--unavailable-"*) exit 0 ;;
        *"kafka-topics"*"--describe"*)
            t_name="$(echo "$*" | awk "{for(i=1;i<=NF;i++) if(\$i==\"--topic\"){print \$(i+1); exit}}")"
            parts=3
            case "$t_name" in
                high-throughput-events|audit-logs) parts=12 ;;
                medium-throughput-events|user-state-changelog) parts=6 ;;
            esac
            printf "Topic: %s TopicId: x PartitionCount: %d ReplicationFactor: 3 Configs: min.insync.replicas=2\n" "$t_name" "$parts"
            printf "Topic: %s Partition: 0 Leader: 1 Replicas: 1,2,3 Isr: 1,2,3\n" "$t_name"
            printf "Topic: %s Partition: 1 Leader: 2 Replicas: 2,3,1 Isr: 2,3,1\n" "$t_name"
            printf "Topic: %s Partition: 2 Leader: 3 Replicas: 3,1,2 Isr: 3,1,2\n" "$t_name"
            exit 0 ;;
        *"kafka-configs"*)
            t_name="$(echo "$*" | awk "{for(i=1;i<=NF;i++) if(\$i==\"--entity-name\"){print \$(i+1); exit}}")"
            printf "  min.insync.replicas=2\n  compression.type=lz4\n  segment.ms=600000\n  max.message.bytes=1048576\n"
            case "$t_name" in
                high-throughput-events|medium-throughput-events) printf "  retention.ms=604800000\n" ;;
                low-latency-commands) printf "  retention.ms=86400000\n" ;;
                audit-logs) printf "  retention.ms=2592000000\n" ;;
                user-state-changelog) printf "  cleanup.policy=compact\n  min.cleanable.dirty.ratio=0.5\n" ;;
            esac
            exit 0 ;;
        *"kafka-console-producer"*)
            if [[ "$*" == *"kiq-kraft-persist-"* ]]; then cat > "${STATE}/persist_msg"; else cat > "${STATE}/last_probe_msg"; fi
            exit 0 ;;
        *"kafka-console-consumer"*)
            if [[ "$*" == *"kiq-kraft-persist-"* ]]; then cat "${STATE}/persist_msg"; else cat "${STATE}/last_probe_msg"; fi
            exit 0 ;;
        *"kafka-consumer-groups"*"--describe"*)
            grp="$(echo "$*" | awk "{for(i=1;i<=NF;i++) if(\$i==\"--group\"){print \$(i+1); exit}}")"
            printf "GROUP TOPIC PARTITION CURRENT-OFFSET LOG-END-OFFSET LAG\n"
            if [ ! -f "${STATE}/saw_down" ]; then
                printf "%s kiq-kraft-persist-runr12 0 1 1 0\n" "$grp"
                printf "%s kiq-kraft-persist-runr12 1 0 0 0\n" "$grp"
            else
                # Swapped partition offsets with IDENTICAL sum (1) — KI10 MUST FAIL!
                printf "%s kiq-kraft-persist-runr12 0 0 0 0\n" "$grp"
                printf "%s kiq-kraft-persist-runr12 1 1 1 0\n" "$grp"
            fi
            exit 0 ;;
        *"kafka-consumer-groups"*) exit 0 ;;
        *"df -Ph"*) printf "Filesystem Size Used Avail Use%% Mounted on\n/dev/vda1 100G 10G 90G 10%% /var/lib/kafka/data\n"; exit 0 ;;
    esac
fi
exit 0
'

r12_e2e_rc=0
r12_e2e_out=""
r12_e2e_out="$(KIQ_DOCKER_BIN="${R12_DIR}/docker" KIQ_STATE_DIR="$R12_KIQ" \
    KIQ_KRAFT_UUID_CMD="${R12_DIR}/uuid-r12" KIQ_KRAFT_STORAGE_INSPECT_CMD="${R12_DIR}/inspect-r12" \
    IT_RUN_ID="runr12" IT_PROJECT_NAME="kiq-pr02-it-runr12" \
    IT_MANIFEST_DIR="${R12_ST}/manifests" IT_EVIDENCE_DIR="${R12_ST}/evidence" \
    PREFLIGHT_SKIP_HOST_PORT_BIND_TEST=true READINESS_POLL_INTERVAL_SECONDS=1 \
    "${REPO_ROOT}/tests/integration/run_kraft_integration_tests.sh" 2>&1)" || r12_e2e_rc=$?

if [ "$r12_e2e_rc" -eq 1 ] && \
   printf "%s" "$r12_e2e_out" | grep -q "\[FAIL   \] KI10 — Topic config or exact committed offset mapping survival failed"; then
    pass_test "KRF2_R12_5" "Mocked KRaft integration runner fails KI10 (exit 1) when post-up partition offsets swap with same sum"
else
    fail_test "KRF2_R12_5" "Runner did not fail KI10 on swapped same-sum partition offsets (rc=${r12_e2e_rc})"
fi

# ==============================================================================
# F01 — Cross-Runtime Lifecycle Serialization (2 tests)
# ==============================================================================
F01_DIR="${TMP_BASE}/f01"
F01_STATE="${TMP_BASE}/f01_state"
F01_LOG="${F01_DIR}/docker.log"
mkdir -p "$F01_DIR" "$F01_STATE"

make_mock_bin "$F01_DIR" "inspect-f01" '
vol="$1"
case "$vol" in
    *_kraft-controller-1-metadata) nid=101 ;;
    *_kraft-controller-2-metadata) nid=102 ;;
    *_kraft-controller-3-metadata) nid=103 ;;
    *_kraft-broker-1-data) nid=1 ;;
    *_kraft-broker-2-data) nid=2 ;;
    *_kraft-broker-3-data) nid=3 ;;
esac
printf "FORMATTED|AbCdEfGhIjKlMnOpQrStUv|%s|1\n" "$nid"
'

make_mock_bin "$F01_DIR" "docker" '
printf "RT=%s %s\n" "${KAFKA_RUNTIME:-unset}" "$*" >> "${MOCK_F01_LOG_FILE:-'"${F01_LOG}"'}"
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.30.0"; exit 0; fi
if [ "$1" = "context" ] && [ "$2" = "show" ]; then echo "desktop-linux"; exit 0; fi
if [ "$1" = "context" ] && [ "$2" = "inspect" ]; then echo "unix:///var/run/docker.sock"; exit 0; fi
if [ "$1" = "info" ]; then
    [[ "$*" == *"{{.ID}}"* ]] && { echo "daemon-f01"; exit 0; }
    echo "linux|aarch64|8|17179869184|/var/lib/docker|overlay2|Docker Desktop"
    exit 0
fi
if [ "$1" = "image" ] && [ "$2" = "inspect" ]; then exit 0; fi
if [ "$1" = "run" ] && [[ "$*" == *"--entrypoint df"* ]]; then
    printf "Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/vda1 104857600 10485760 94371840 10%% /var/lib/kafka/data\n"
    exit 0
fi
if [ "$1" = "network" ] && [ "$2" = "ls" ]; then exit 0; fi
if [ "$1" = "volume" ] && [ "$2" = "ls" ]; then
    case "${MOCK_F01_VOLS:-none}" in
        kraft)
            for k in kraft-controller-1-metadata kraft-controller-2-metadata kraft-controller-3-metadata kraft-broker-1-data kraft-broker-2-data kraft-broker-3-data; do
                echo "f01-kraft-proj_${k}"
            done ;;
        zk)
            echo "f01-zk-proj_zookeeper-1-data"
            echo "f01-zk-proj_kafka-1-data" ;;
    esac
    exit 0
fi
if [ "$1" = "volume" ] && [ "$2" = "inspect" ]; then
    vol="${@: -1}"
    fmt="$4"
    if [[ "$vol" == f01-kraft-proj_* ]]; then
        vk="${vol#f01-kraft-proj_}"
        [[ "$fmt" == *"|"* ]] && echo "f01-kraft-proj|${vk}|'"${REPO_ROOT}"'|kraft" || echo "'"${REPO_ROOT}"'"
    else
        vk="${vol#f01-zk-proj_}"
        [[ "$fmt" == *"|"* ]] && echo "f01-zk-proj|${vk}|'"${REPO_ROOT}"'|zookeeper" || echo "'"${REPO_ROOT}"'"
    fi
    exit 0
fi
if [ "$1" = "ps" ]; then
    for a in "$@"; do
        if [[ "$a" == volume=* ]]; then exit 0; fi
        if [[ "$a" == *"com.kiq.runtime"* ]]; then
            case "${MOCK_F01_PS:-none}" in
                kraft) echo "c1|'"${REPO_ROOT}"'|kafka-controller-1|kraft|'"${REPO_ROOT}"'/docker-compose.kraft.yml" ;;
                zk) echo "z1|'"${REPO_ROOT}"'|zookeeper-1|zookeeper|'"${REPO_ROOT}"'/docker-compose.yml" ;;
            esac
            exit 0
        fi
        if [[ "$a" == *"{{.Label \"com.docker.compose.service\"}}|{{.State}}"* ]]; then
            if [ "${MOCK_F01_PS:-none}" = "zk" ]; then
                printf "zookeeper-1|running|Up 10s (healthy)|z1\nzookeeper-2|running|Up 10s (healthy)|z2\nzookeeper-3|running|Up 10s (healthy)|z3\n"
                printf "kafka-1|running|Up 10s (healthy)|b1\nkafka-2|running|Up 10s (healthy)|b2\nkafka-3|running|Up 10s (healthy)|b3\n"
            elif [ "${MOCK_F01_PS:-none}" = "kraft" ]; then
                printf "kafka-controller-1|running|Up 10s (healthy)|c1\nkafka-controller-2|running|Up 10s (healthy)|c2\nkafka-controller-3|running|Up 10s (healthy)|c3\n"
                printf "kafka-1|running|Up 10s (healthy)|b1\nkafka-2|running|Up 10s (healthy)|b2\nkafka-3|running|Up 10s (healthy)|b3\n"
            fi
            exit 0
        fi
    done
    exit 0
fi
if [ "$1" = "compose" ]; then
    case "$*" in
        *" up -d zookeeper-1"*)
            if [ "${MOCK_F01_SLOW_ZK:-0}" = "1" ]; then
                touch "'"${F01_DIR}"'/zk_holding_lock"
                sleep 3
            fi
            exit 0 ;;
        *" up -d kafka-controller-1"*)
            if [ "${MOCK_F01_SLOW_KRAFT:-0}" = "1" ]; then
                touch "'"${F01_DIR}"'/kraft_holding_lock"
                sleep 3
            fi
            exit 0 ;;
        *"config --quiet"*|*" stop "*|*" up -d "*|*" down"*|*" restart"*) exit 0 ;;
        *"exec -T zookeeper-1"*) printf "Mode: leader\n"; exit 0 ;;
        *"exec -T zookeeper-2"*|*"exec -T zookeeper-3"*) printf "Mode: follower\n"; exit 0 ;;
        *"kafka-metadata-quorum"*"describe --status"*)
            printf "ClusterId: AbCdEfGhIjKlMnOpQrStUv\nLeaderId: 101\nLeaderEpoch: 2\nHighWatermark: 10\nMaxFollowerLag: 0\nMaxFollowerLagTimeMs: 0\nCurrentVoters: [101, 102, 103]\n"; exit 0 ;;
        *"kafka-metadata-quorum"*"describe --replication"*)
            printf "NodeId DirectoryId LogEndOffset Lag LastFetchTimestamp LastCaughtUpTimestamp Status\n"
            printf "101 d1 10 0 1731400000000 1731400000000 Leader\n102 d2 10 0 1731400000000 1731400000000 Follower\n103 d3 10 0 1731400000000 1731400000000 Follower\n"; exit 0 ;;
        *"kafka-broker-api-versions"*)
            printf "kafka-1:19092 (id: 1 rack: rack-1) -> (ApiVersion)\nkafka-2:19093 (id: 2 rack: rack-2) -> (ApiVersion)\nkafka-3:19094 (id: 3 rack: rack-3) -> (ApiVersion)\n"; exit 0 ;;
        *"kafka-cluster cluster-id"*) printf "Cluster ID: AbCdEfGhIjKlMnOpQrStUv\n"; exit 0 ;;
        *"kafka-topics"*"--list"*|*"--create"*|*"--delete"*|*"--under-"*|*"--unavailable-"*) exit 0 ;;
        *"kafka-topics"*"--describe"*)
            t_name="$(echo "$*" | awk "{for(i=1;i<=NF;i++) if(\$i==\"--topic\"){print \$(i+1); exit}}")"
            printf "Topic: %s TopicId: x PartitionCount: 3 ReplicationFactor: 3 Configs: min.insync.replicas=2\n" "$t_name"
            printf "Topic: %s Partition: 0 Leader: 1 Replicas: 1,2,3 Isr: 1,2,3\nTopic: %s Partition: 1 Leader: 2 Replicas: 2,3,1 Isr: 2,3,1\nTopic: %s Partition: 2 Leader: 3 Replicas: 3,1,2 Isr: 3,1,2\n" "$t_name" "$t_name" "$t_name"
            exit 0 ;;
        *"kafka-console-producer"*) cat > "'"${F01_DIR}"'/last_msg"; exit 0 ;;
        *"kafka-console-consumer"*) cat "'"${F01_DIR}"'/last_msg"; exit 0 ;;
        *"kafka-consumer-groups"*) exit 0 ;;
        *"df -Ph"*) printf "Filesystem Size Used Avail Use%% Mounted on\n/dev/vda1 100G 10G 90G 10%% /var/lib/kafka/data\n"; exit 0 ;;
    esac
fi
exit 0
'

# KRF2_F01_1 (D01): Simultaneous ZooKeeper and KRaft startup against the same Compose project cannot both mutate.
# Preserve independent Docker command logs for BOTH directions (never clear Direction A evidence before verifying it).
F01_LOG_A="${F01_DIR}/docker_dir_a.log"
F01_LOG_B="${F01_DIR}/docker_dir_b.log"
: > "$F01_LOG_A"
: > "$F01_LOG_B"

# Direction A: ZooKeeper holds lock -> concurrent KRaft start rejected before any KRaft mutation
rm -f "${F01_DIR}/zk_holding_lock"
MOCK_F01_LOG_FILE="$F01_LOG_A" MOCK_F01_SLOW_ZK=1 MOCK_F01_PS=zk KIQ_DOCKER_BIN="${F01_DIR}/docker" KIQ_STATE_DIR="$F01_STATE" \
    KAFKA_RUNTIME=zookeeper COMPOSE_PROJECT_NAME="f01-shared" PREFLIGHT_SKIP_HOST_PORT_BIND_TEST=true \
    "${REPO_ROOT}/scripts/start-cluster.sh" --core-only >/dev/null 2>&1 &
zk_bg_pid=$!
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    [ -f "${F01_DIR}/zk_holding_lock" ] && break
    sleep 0.2
done
f01_kraft_rc=0
f01_kraft_out=""
f01_kraft_out="$(MOCK_F01_LOG_FILE="$F01_LOG_A" KIQ_DOCKER_BIN="${F01_DIR}/docker" KIQ_STATE_DIR="$F01_STATE" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="f01-shared" PREFLIGHT_SKIP_HOST_PORT_BIND_TEST=true \
    "${REPO_ROOT}/scripts/start-cluster.sh" --core-only 2>&1)" || f01_kraft_rc=$?
wait "$zk_bg_pid" || true

# Direction B: KRaft holds lock -> concurrent ZooKeeper start rejected before any ZooKeeper mutation
mkdir -p "${F01_STATE}/identities/daemon-f01"
cat > "${F01_STATE}/identities/daemon-f01/f01-kraft-proj.json" <<EOF
{"schema_version":1,"runtime_mode":"kraft","docker_daemon_id":"daemon-f01","project":"f01-kraft-proj","repo_root":"${REPO_ROOT}","cluster_id":"AbCdEfGhIjKlMnOpQrStUv","initialized":true}
EOF
rm -f "${F01_DIR}/kraft_holding_lock"
MOCK_F01_LOG_FILE="$F01_LOG_B" MOCK_F01_SLOW_KRAFT=1 MOCK_F01_PS=kraft MOCK_F01_VOLS=kraft KIQ_DOCKER_BIN="${F01_DIR}/docker" KIQ_STATE_DIR="$F01_STATE" \
    KIQ_KRAFT_STORAGE_INSPECT_CMD="${F01_DIR}/inspect-f01" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="f01-kraft-proj" PREFLIGHT_SKIP_HOST_PORT_BIND_TEST=true \
    "${REPO_ROOT}/scripts/start-cluster.sh" --core-only >/dev/null 2>&1 &
kr_bg_pid=$!
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    [ -f "${F01_DIR}/kraft_holding_lock" ] && break
    sleep 0.2
done
f01_zk_rc=0
f01_zk_out=""
f01_zk_out="$(MOCK_F01_LOG_FILE="$F01_LOG_B" KIQ_DOCKER_BIN="${F01_DIR}/docker" KIQ_STATE_DIR="$F01_STATE" \
    KAFKA_RUNTIME=zookeeper COMPOSE_PROJECT_NAME="f01-kraft-proj" PREFLIGHT_SKIP_HOST_PORT_BIND_TEST=true \
    "${REPO_ROOT}/scripts/start-cluster.sh" --core-only 2>&1)" || f01_zk_rc=$?
wait "$kr_bg_pid" || true

if [ -f "${F01_DIR}/zk_holding_lock" ] && [ "$f01_kraft_rc" -ne 0 ] && \
   printf "%s" "$f01_kraft_out" | grep -q "lifecycle/initialization lock already held" && \
   ! grep -Eq "RT=kraft .*(up -d|stop|down|volume rm)" "$F01_LOG_A" && \
   [ -f "${F01_DIR}/kraft_holding_lock" ] && [ "$f01_zk_rc" -ne 0 ] && \
   printf "%s" "$f01_zk_out" | grep -q "lifecycle/initialization lock already held" && \
   ! grep -Eq "RT=zookeeper .*(up -d|stop|down|volume rm)" "$F01_LOG_B" && \
   [ ! -e "${F01_STATE}/identities/daemon-f01/f01-shared.init.lock" ] && \
   [ ! -e "${F01_STATE}/identities/daemon-f01/f01-kraft-proj.init.lock" ]; then
    pass_test "KRF2_F01_1" "Simultaneous ZooKeeper and KRaft startup serialized with independent logs and zero unauthorized mutation in both directions"
else
    fail_test "KRF2_F01_1" "Cross-runtime startup serialization failed (kraft_rc=${f01_kraft_rc}, zk_rc=${f01_zk_rc})"
fi

# KRF2_F01_2 (D02): Conflicting cross-mode down and purge rejected with exact Cross-mode ownership reason & zero mutations
F01_LOG_C="${F01_DIR}/docker_xmode_ops.log"
: > "$F01_LOG_C"
f01_2_ok=true
out_zk_down=""; rc_zk_down=0
out_zk_down="$(MOCK_F01_LOG_FILE="$F01_LOG_C" MOCK_F01_PS=kraft MOCK_F01_VOLS=kraft KIQ_DOCKER_BIN="${F01_DIR}/docker" KIQ_STATE_DIR="$F01_STATE" \
    KAFKA_RUNTIME=zookeeper COMPOSE_PROJECT_NAME="f01-kraft-proj" \
    "${REPO_ROOT}/scripts/stop-cluster.sh" down 2>&1)" || rc_zk_down=$?
[ "$rc_zk_down" -ne 0 ] && printf "%s" "$out_zk_down" | grep -q "Cross-mode" || f01_2_ok=false

out_zk_purge=""; rc_zk_purge=0
out_zk_purge="$(MOCK_F01_LOG_FILE="$F01_LOG_C" MOCK_F01_PS=kraft MOCK_F01_VOLS=kraft KIQ_DOCKER_BIN="${F01_DIR}/docker" KIQ_STATE_DIR="$F01_STATE" \
    KAFKA_RUNTIME=zookeeper COMPOSE_PROJECT_NAME="f01-kraft-proj" \
    "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "f01-kraft-proj" 2>&1)" || rc_zk_purge=$?
[ "$rc_zk_purge" -ne 0 ] && printf "%s" "$out_zk_purge" | grep -q "Cross-mode" || f01_2_ok=false

out_kr_down=""; rc_kr_down=0
out_kr_down="$(MOCK_F01_LOG_FILE="$F01_LOG_C" MOCK_F01_PS=zk MOCK_F01_VOLS=zk KIQ_DOCKER_BIN="${F01_DIR}/docker" KIQ_STATE_DIR="$F01_STATE" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="f01-zk-proj" \
    "${REPO_ROOT}/scripts/stop-cluster.sh" down 2>&1)" || rc_kr_down=$?
[ "$rc_kr_down" -ne 0 ] && printf "%s" "$out_kr_down" | grep -q "Cross-mode" || f01_2_ok=false

out_kr_purge=""; rc_kr_purge=0
out_kr_purge="$(MOCK_F01_LOG_FILE="$F01_LOG_C" MOCK_F01_PS=zk MOCK_F01_VOLS=zk KIQ_DOCKER_BIN="${F01_DIR}/docker" KIQ_STATE_DIR="$F01_STATE" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="f01-zk-proj" \
    "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "f01-zk-proj" 2>&1)" || rc_kr_purge=$?
[ "$rc_kr_purge" -ne 0 ] && printf "%s" "$out_kr_purge" | grep -q "Cross-mode" || f01_2_ok=false

grep -Eq " down|volume rm| stop" "$F01_LOG_C" && f01_2_ok=false
[ ! -e "${F01_STATE}/identities/daemon-f01/f01-kraft-proj.init.lock" ] || f01_2_ok=false
[ ! -e "${F01_STATE}/identities/daemon-f01/f01-zk-proj.init.lock" ] || f01_2_ok=false
if [ "$f01_2_ok" = "true" ]; then
    pass_test "KRF2_F01_2" "Conflicting cross-mode down and purge rejected with exact Cross-mode ownership errors and zero mutations"
else
    fail_test "KRF2_F01_2" "Cross-mode down/purge rejection lacked exact reason or performed mutation"
fi

# ==============================================================================
# F02 — Core-Only Restart Makefile Interface (1 comprehensive test)
# ==============================================================================
F02_DIR="${TMP_BASE}/f02"
F02_STATE="${TMP_BASE}/f02_state"
F02_LOG="${F02_DIR}/docker.log"
mkdir -p "$F02_DIR" "${F02_STATE}/identities/daemon-f02"
cat > "${F02_STATE}/identities/daemon-f02/f02-proj.json" <<EOF
{"schema_version":1,"runtime_mode":"kraft","docker_daemon_id":"daemon-f02","project":"f02-proj","repo_root":"${REPO_ROOT}","cluster_id":"AbCdEfGhIjKlMnOpQrStUv","initialized":true}
EOF

make_mock_bin "$F02_DIR" "docker" '
printf "%s\n" "$*" >> "'"${F02_LOG}"'"
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.30.0"; exit 0; fi
if [ "$1" = "context" ] && [ "$2" = "show" ]; then echo "desktop-linux"; exit 0; fi
if [ "$1" = "context" ] && [ "$2" = "inspect" ]; then echo "unix:///var/run/docker.sock"; exit 0; fi
if [ "$1" = "info" ]; then
    [[ "$*" == *"{{.ID}}"* ]] && { echo "daemon-f02"; exit 0; }
    echo "linux|aarch64|8|17179869184|/var/lib/docker|overlay2|Docker Desktop"
    exit 0
fi
if [ "$1" = "image" ] && [ "$2" = "inspect" ]; then
    if [ "${MOCK_F02_MISSING_AUX:-1}" = "1" ] && { [[ "$3" == *"kafka-ui"* ]] || [[ "$3" == *"jmx-exporter"* ]]; }; then
        exit 1
    fi
    exit 0
fi
if [ "$1" = "manifest" ]; then exit 1; fi
if [ "$1" = "run" ] && [[ "$*" == *"--entrypoint df"* ]]; then
    printf "Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/vda1 104857600 10485760 94371840 10%% /var/lib/kafka/data\n"
    exit 0
fi
if [ "$1" = "network" ] && [ "$2" = "ls" ]; then exit 0; fi
if [ "$1" = "volume" ] && [ "$2" = "ls" ]; then
    if [ "${MOCK_F02_MODE:-kraft}" = "kraft" ]; then
        for k in kraft-controller-1-metadata kraft-controller-2-metadata kraft-controller-3-metadata kraft-broker-1-data kraft-broker-2-data kraft-broker-3-data; do
            echo "f02-proj_${k}"
        done
    fi
    exit 0
fi
if [ "$1" = "volume" ] && [ "$2" = "inspect" ]; then
    vol="${@: -1}"
    vk="${vol#f02-proj_}"
    fmt="$4"
    [[ "$fmt" == *"|"* ]] && echo "f02-proj|${vk}|'"${REPO_ROOT}"'|kraft" || echo "'"${REPO_ROOT}"'"
    exit 0
fi
if [ "$1" = "ps" ]; then
    for a in "$@"; do
        if [[ "$a" == *"com.kiq.runtime"* ]]; then
            if [ "${MOCK_F02_MODE:-kraft}" = "kraft" ]; then
                echo "c1|'"${REPO_ROOT}"'|kafka-controller-1|kraft|'"${REPO_ROOT}"'/docker-compose.kraft.yml"
            else
                echo "z1|'"${REPO_ROOT}"'|zookeeper-1|zookeeper|'"${REPO_ROOT}"'/docker-compose.yml"
            fi
            exit 0
        fi
        if [[ "$a" == *"{{.Label \"com.docker.compose.service\"}}|{{.State}}"* ]]; then
            printf "kafka-controller-1|running|Up 10s (healthy)|c1\nkafka-controller-2|running|Up 10s (healthy)|c2\nkafka-controller-3|running|Up 10s (healthy)|c3\n"
            printf "kafka-1|running|Up 10s (healthy)|b1\nkafka-2|running|Up 10s (healthy)|b2\nkafka-3|running|Up 10s (healthy)|b3\n"
            exit 0
        fi
    done
    exit 0
fi
if [ "$1" = "compose" ]; then
    case "$*" in
        *"config --quiet"*|*" stop "*|*" up -d "*|*" restart"*) exit 0 ;;
        *"kafka-metadata-quorum"*"describe --status"*)
            printf "ClusterId: AbCdEfGhIjKlMnOpQrStUv\nLeaderId: 101\nLeaderEpoch: 2\nHighWatermark: 10\nMaxFollowerLag: 0\nMaxFollowerLagTimeMs: 0\nCurrentVoters: [101, 102, 103]\n"; exit 0 ;;
        *"kafka-metadata-quorum"*"describe --replication"*)
            printf "NodeId DirectoryId LogEndOffset Lag LastFetchTimestamp LastCaughtUpTimestamp Status\n"
            printf "101 d1 10 0 1731400000000 1731400000000 Leader\n102 d2 10 0 1731400000000 1731400000000 Follower\n103 d3 10 0 1731400000000 1731400000000 Follower\n"; exit 0 ;;
        *"kafka-broker-api-versions"*)
            printf "kafka-1:19092 (id: 1 rack: rack-1) -> (ApiVersion)\nkafka-2:19093 (id: 2 rack: rack-2) -> (ApiVersion)\nkafka-3:19094 (id: 3 rack: rack-3) -> (ApiVersion)\n"; exit 0 ;;
        *"kafka-cluster cluster-id"*) printf "Cluster ID: AbCdEfGhIjKlMnOpQrStUv\n"; exit 0 ;;
        *"kafka-topics"*"--list"*|*"--create"*|*"--delete"*|*"--under-"*|*"--unavailable-"*) exit 0 ;;
        *"kafka-topics"*"--describe"*)
            t_name="$(echo "$*" | awk "{for(i=1;i<=NF;i++) if(\$i==\"--topic\"){print \$(i+1); exit}}")"
            printf "Topic: %s TopicId: x PartitionCount: 3 ReplicationFactor: 3 Configs: min.insync.replicas=2\n" "$t_name"
            printf "Topic: %s Partition: 0 Leader: 1 Replicas: 1,2,3 Isr: 1,2,3\nTopic: %s Partition: 1 Leader: 2 Replicas: 2,3,1 Isr: 2,3,1\nTopic: %s Partition: 2 Leader: 3 Replicas: 3,1,2 Isr: 3,1,2\n" "$t_name" "$t_name" "$t_name"
            exit 0 ;;
        *"kafka-console-producer"*) cat > "'"${F02_DIR}"'/last_msg"; exit 0 ;;
        *"kafka-console-consumer"*) cat "'"${F02_DIR}"'/last_msg"; exit 0 ;;
        *"kafka-consumer-groups"*) exit 0 ;;
        *"df -Ph"*) printf "Filesystem Size Used Avail Use%% Mounted on\n/dev/vda1 100G 10G 90G 10%% /var/lib/kafka/data\n"; exit 0 ;;
    esac
fi
exit 0
'

f02_ok=true
# 1. Explicit `make restart-core` in KRaft succeeds even when kafka-ui & jmx-exporter images are unavailable and never starts aux
: > "$F02_LOG"
MOCK_F02_MISSING_AUX=1 KIQ_DOCKER_BIN="${F02_DIR}/docker" KIQ_STATE_DIR="$F02_STATE" \
    KIQ_KRAFT_STORAGE_INSPECT_CMD="${F01_DIR}/inspect-f01" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="f02-proj" PREFLIGHT_SKIP_HOST_PORT_BIND_TEST=true \
    make -s -C "$REPO_ROOT" restart-core >/dev/null 2>&1 || f02_ok=false
grep -Eq "up -d .*kafka-ui|up -d .*jmx-exporter|stop .*kafka-ui|stop .*jmx-exporter" "$F02_LOG" && f02_ok=false
grep -q "up -d kafka-controller-1 kafka-controller-2 kafka-controller-3" "$F02_LOG" || f02_ok=false

# 2. `CORE_ONLY=true make restart` also propagates core-only intent
: > "$F02_LOG"
MOCK_F02_MISSING_AUX=1 KIQ_DOCKER_BIN="${F02_DIR}/docker" KIQ_STATE_DIR="$F02_STATE" \
    KIQ_KRAFT_STORAGE_INSPECT_CMD="${F01_DIR}/inspect-f01" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="f02-proj" CORE_ONLY=true PREFLIGHT_SKIP_HOST_PORT_BIND_TEST=true \
    make -s -C "$REPO_ROOT" restart >/dev/null 2>&1 || f02_ok=false
grep -Eq "up -d .*kafka-ui|up -d .*jmx-exporter" "$F02_LOG" && f02_ok=false

# 3. Existing full `make restart` still requires aux images (fails when missing) and reconciles aux when present
MOCK_F02_MISSING_AUX=1 KIQ_DOCKER_BIN="${F02_DIR}/docker" KIQ_STATE_DIR="$F02_STATE" \
    KIQ_KRAFT_STORAGE_INSPECT_CMD="${F01_DIR}/inspect-f01" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="f02-proj" PREFLIGHT_SKIP_HOST_PORT_BIND_TEST=true \
    make -s -C "$REPO_ROOT" restart >/dev/null 2>&1 && f02_ok=false
: > "$F02_LOG"
MOCK_F02_MISSING_AUX=0 KIQ_DOCKER_BIN="${F02_DIR}/docker" KIQ_STATE_DIR="$F02_STATE" \
    KIQ_KRAFT_STORAGE_INSPECT_CMD="${F01_DIR}/inspect-f01" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="f02-proj" PREFLIGHT_SKIP_HOST_PORT_BIND_TEST=true \
    make -s -C "$REPO_ROOT" restart >/dev/null 2>&1 || f02_ok=false
grep -q "up -d kafka-ui jmx-exporter" "$F02_LOG" || f02_ok=false

# 4. ZooKeeper `make restart-core` restarts ONLY core ZK+Kafka services (never aux)
: > "$F02_LOG"
MOCK_F02_MODE=zk KIQ_DOCKER_BIN="${F02_DIR}/docker" KIQ_STATE_DIR="$F02_STATE" \
    KAFKA_RUNTIME=zookeeper COMPOSE_PROJECT_NAME="f02-zk" \
    make -s -C "$REPO_ROOT" restart-core >/dev/null 2>&1 || f02_ok=false
grep -q "restart zookeeper-1 zookeeper-2 zookeeper-3 kafka-1 kafka-2 kafka-3" "$F02_LOG" || f02_ok=false
grep -Eq "restart.*(kafka-ui|jmx-exporter)" "$F02_LOG" && f02_ok=false

if [ "$f02_ok" = "true" ]; then
    pass_test "KRF2_F02_1" "Makefile restart-core & CORE_ONLY=true propagate core-only intent while preserving full make restart"
else
    fail_test "KRF2_F02_1" "Makefile core-only restart propagation or full restart preservation failed"
fi

printf "\nKIQ-PR02-FIX02 Lifecycle Safety Closure Summary: passed=%d failed=%d\n" "$PASS_COUNT" "$FAIL_COUNT"
if [ "$FAIL_COUNT" -gt 0 ]; then
    exit 1
fi
exit 0
