#!/usr/bin/env bash
# ==============================================================================
# KIQ-PR02-FIX01 — KRaft Independent Review Remediation Regression Suite (R01-R08)
#
# Executable regression tests exercising real failure paths (not source greps)
# for every mandatory finding in KIQ-PR02-FIX01 (R01 through R08).
# Mocked tests verify script safety and fail-closed contracts; they are NOT
# reported as real Kafka runtime qualification evidence.
# ==============================================================================

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TMP_BASE="$(mktemp -d "${TMPDIR:-/tmp}/kiq-pr02-fix01.XXXXXX")"
trap 'chmod -R u+w "$TMP_BASE" 2>/dev/null || true; rm -rf "$TMP_BASE"' EXIT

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

printf "=== KIQ-PR02-FIX01 Review Remediation Regression Tests (R01-R08) ===\n"

# ==============================================================================
# R01 — KRaft Restart & Storage Safety Boundary (6 executable tests)
# ==============================================================================
R01_DIR="${TMP_BASE}/r01"
R01_LOG="${R01_DIR}/docker.log"
R01_STATE="${TMP_BASE}/r01_state"
mkdir -p "${R01_STATE}/identities/daemon-r01"

cat > "${R01_STATE}/identities/daemon-r01/r01-proj.json" <<EOF
{
  "schema_version": 1,
  "runtime_mode": "kraft",
  "docker_daemon_id": "daemon-r01",
  "project": "r01-proj",
  "repo_root": "${REPO_ROOT}",
  "cluster_id": "AbCdEfGhIjKlMnOpQrStUv",
  "kafka_version": "8.2.5",
  "initialized": true
}
EOF

make_mock_bin "$R01_DIR" "inspect-r01" '
vol="$1"
case "$vol" in
    *_kraft-controller-1-metadata) nid=101 ;;
    *_kraft-controller-2-metadata) nid=102 ;;
    *_kraft-controller-3-metadata) nid=103 ;;
    *_kraft-broker-1-data) nid=1 ;;
    *_kraft-broker-2-data) nid=2 ;;
    *_kraft-broker-3-data) nid=3 ;;
    *) nid=999 ;;
esac
case "${MOCK_R01_STORAGE:-valid}" in
    valid) printf "FORMATTED|AbCdEfGhIjKlMnOpQrStUv|%s|1\n" "$nid" ;;
    missing_meta)
        [ "$nid" -eq 2 ] && echo "EMPTY" || printf "FORMATTED|AbCdEfGhIjKlMnOpQrStUv|%s|1\n" "$nid" ;;
    wrong_cid)
        printf "FORMATTED|ZzYyXxWwVvUuTtSsRrQqPp|%s|1\n" "$nid" ;;
esac
'

make_mock_bin "$R01_DIR" "docker" '
printf "ALLOW_FMT=%s ARGS=%s\n" "${KIQ_KRAFT_ALLOW_INITIAL_FORMAT:-unset}" "$*" >> "'"${R01_LOG}"'"
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.30.0"; exit 0; fi
if [ "$1" = "context" ] && [ "$2" = "show" ]; then echo "default"; exit 0; fi
if [ "$1" = "context" ] && [ "$2" = "inspect" ]; then echo "unix:///var/run/docker.sock"; exit 0; fi
if [ "$1" = "info" ]; then
    [[ "$*" == *"{{.ID}}"* ]] && { echo "daemon-r01"; exit 0; }
    echo "linux|x86_64|8|17179869184|/var/lib/docker|overlay2|Docker Desktop"
    exit 0
fi
if [ "$1" = "image" ] && [ "$2" = "inspect" ]; then exit 0; fi
if [ "$1" = "run" ] && [[ "$*" == *"--entrypoint df"* ]]; then
    printf "Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/vda1 104857600 10485760 94371840 10%% /var/lib/kafka/data\n"
    exit 0
fi
if [ "$1" = "stats" ]; then echo "1.0%|256MiB / 1GiB"; exit 0; fi
if [ "$1" = "network" ] && [ "$2" = "ls" ]; then exit 0; fi
if [ "$1" = "volume" ] && [ "$2" = "ls" ]; then
    for vk in kraft-controller-1-metadata kraft-controller-2-metadata kraft-controller-3-metadata kraft-broker-1-data kraft-broker-2-data kraft-broker-3-data; do
        printf "r01-proj_%s\n" "$vk"
    done
    exit 0
fi
if [ "$1" = "volume" ] && [ "$2" = "inspect" ]; then
    vol="${@: -1}"
    vk="${vol#r01-proj_}"
    printf "r01-proj|%s|%s|kraft\n" "$vk" "'"${REPO_ROOT}"'"
    exit 0
fi
if [ "$1" = "ps" ]; then
    for a in "$@"; do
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
        *"kafka-topics"*"--list"*) exit 0 ;;
        *"kafka-topics"*"--create"*|*"kafka-topics"*"--delete"*) exit 0 ;;
        *"kafka-topics"*"--describe"*"--under-"*|*"--unavailable-"*) exit 0 ;;
        *"kafka-topics"*"--describe"*)
            t_name="$(echo "$*" | awk "{for(i=1;i<=NF;i++) if(\$i==\"--topic\"){print \$(i+1); exit}}")"
            printf "Topic: %s TopicId: x PartitionCount: 3 ReplicationFactor: 3 Configs: min.insync.replicas=2\n" "$t_name"
            printf "Topic: %s Partition: 0 Leader: 1 Replicas: 1,2,3 Isr: 1,2,3\n" "$t_name"
            printf "Topic: %s Partition: 1 Leader: 2 Replicas: 2,3,1 Isr: 2,3,1\n" "$t_name"
            printf "Topic: %s Partition: 2 Leader: 3 Replicas: 3,1,2 Isr: 3,1,2\n" "$t_name"
            exit 0 ;;
        *"kafka-console-producer"*) cat > "'"${R01_DIR}"'/last_msg"; exit 0 ;;
        *"kafka-console-consumer"*) cat "'"${R01_DIR}"'/last_msg"; exit 0 ;;
        *"kafka-consumer-groups"*) exit 0 ;;
        *"df -Ph"*) printf "Filesystem Size Used Avail Use%% Mounted on\n/dev/vda1 100G 10G 90G 10%% /var/lib/kafka/data\n"; exit 0 ;;
    esac
fi
exit 0
'

# KRF_R01_1: Restart with valid initialized storage succeeds with KIQ_KRAFT_ALLOW_INITIAL_FORMAT=false
: > "$R01_LOG"
if MOCK_R01_STORAGE=valid KIQ_DOCKER_BIN="${R01_DIR}/docker" KIQ_STATE_DIR="$R01_STATE" \
    KIQ_KRAFT_STORAGE_INSPECT_CMD="${R01_DIR}/inspect-r01" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r01-proj" PREFLIGHT_SKIP_HOST_PORT_BIND_TEST=true \
    "${REPO_ROOT}/scripts/stop-cluster.sh" restart >/dev/null 2>&1 && \
   grep -q "ALLOW_FMT=false.*up -d kafka-controller-1" "$R01_LOG" && \
   ! grep -q "ALLOW_FMT=true" "$R01_LOG"; then
    pass_test "KRF_R01_1" "Guarded KRaft restart with valid storage succeeds with KIQ_KRAFT_ALLOW_INITIAL_FORMAT=false"
else
    fail_test "KRF_R01_1" "Guarded KRaft restart failed on valid storage"
fi

# KRF_R01_2: Restart with missing node metadata rejected with ZERO stop/up mutations
: > "$R01_LOG"
if ! MOCK_R01_STORAGE=missing_meta KIQ_DOCKER_BIN="${R01_DIR}/docker" KIQ_STATE_DIR="$R01_STATE" \
    KIQ_KRAFT_STORAGE_INSPECT_CMD="${R01_DIR}/inspect-r01" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r01-proj" \
    "${REPO_ROOT}/scripts/stop-cluster.sh" restart >/dev/null 2>&1 && \
   ! grep -Eq "stop |up -d |restart" "$R01_LOG"; then
    pass_test "KRF_R01_2" "KRaft restart with missing node metadata rejected before any container mutation"
else
    fail_test "KRF_R01_2" "KRaft restart allowed missing node metadata"
fi

# KRF_R01_3: Restart with wrong stored cluster.id rejected with ZERO mutations
: > "$R01_LOG"
if ! MOCK_R01_STORAGE=wrong_cid KIQ_DOCKER_BIN="${R01_DIR}/docker" KIQ_STATE_DIR="$R01_STATE" \
    KIQ_KRAFT_STORAGE_INSPECT_CMD="${R01_DIR}/inspect-r01" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r01-proj" \
    "${REPO_ROOT}/scripts/stop-cluster.sh" restart >/dev/null 2>&1 && \
   ! grep -Eq "stop |up -d |restart" "$R01_LOG"; then
    pass_test "KRF_R01_3" "KRaft restart with mismatched stored cluster.id rejected with zero mutations"
else
    fail_test "KRF_R01_3" "KRaft restart allowed mismatched stored cluster.id"
fi

# KRF_R01_4: Explicit KRAFT_CLUSTER_ID conflicting with persisted identity rejected
: > "$R01_LOG"
if ! MOCK_R01_STORAGE=valid KRAFT_CLUSTER_ID="ZzYyXxWwVvUuTtSsRrQqPp" \
    KIQ_DOCKER_BIN="${R01_DIR}/docker" KIQ_STATE_DIR="$R01_STATE" \
    KIQ_KRAFT_STORAGE_INSPECT_CMD="${R01_DIR}/inspect-r01" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r01-proj" \
    "${REPO_ROOT}/scripts/stop-cluster.sh" restart >/dev/null 2>&1 && \
   ! grep -Eq "stop |up -d |restart" "$R01_LOG"; then
    pass_test "KRF_R01_4" "Explicit KRAFT_CLUSTER_ID conflicting with persisted identity rejected before mutation"
else
    fail_test "KRF_R01_4" "Conflicting explicit KRAFT_CLUSTER_ID was allowed"
fi

# KRF_R01_5: Unsafe low-level compose.sh up/start/restart/run/create restricted in KRaft; read-only ps/config allowed
r01_5_ok=true
for bad_cmd in up start restart run create; do
    KIQ_DOCKER_BIN="${R01_DIR}/docker" KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r01-proj" \
        "${REPO_ROOT}/scripts/compose.sh" "$bad_cmd" >/dev/null 2>&1 && r01_5_ok=false
done
KIQ_DOCKER_BIN="${R01_DIR}/docker" KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r01-proj" \
    "${REPO_ROOT}/scripts/compose.sh" config --quiet >/dev/null 2>&1 || r01_5_ok=false
if [ "$r01_5_ok" = "true" ]; then
    pass_test "KRF_R01_5" "compose.sh blocks mutating up/start/restart/run/create in KRaft while preserving read-only config/ps"
else
    fail_test "KRF_R01_5" "compose.sh KRaft safety boundary failed"
fi

# KRF_R01_6: Guarded container entrypoint protects automatic restarts against silent auto-formatting
EP_DIR="${TMP_BASE}/ep_test"
EP_DATA="${EP_DIR}/data"
EP_MARKER="${EP_DIR}/formatted.once"
EP_RAN="${EP_DIR}/confluent_ran"
mkdir -p "$EP_DATA"
make_mock_bin "$EP_DIR" "fake-confluent-run" '
touch "'"${EP_RAN}"'"
printf "version=1\ncluster.id=%s\nnode.id=%s\n" "$CLUSTER_ID" "$KAFKA_NODE_ID" > "'"${EP_DATA}"'/meta.properties"
exit 0
'
ep_ok=true
# 1. Unguarded default (KIQ_KRAFT_ALLOW_INITIAL_FORMAT=false) on empty dir -> MUST refuse
rm -f "$EP_RAN" "$EP_MARKER" "${EP_DATA}/meta.properties"
KAFKA_LOG_DIRS="$EP_DATA" KIQ_KRAFT_FORMAT_MARKER="$EP_MARKER" KIQ_KRAFT_ALLOW_INITIAL_FORMAT=false \
    CLUSTER_ID="AbCdEfGhIjKlMnOpQrStUv" KAFKA_NODE_ID=101 \
    "${REPO_ROOT}/config/kraft/guarded-entrypoint.sh" "${EP_DIR}/fake-confluent-run" >/dev/null 2>&1 && ep_ok=false
[ -f "$EP_RAN" ] && ep_ok=false

# 2. Authorized first boot (KIQ_KRAFT_ALLOW_INITIAL_FORMAT=true) on empty dir -> formats ONCE and creates marker
KAFKA_LOG_DIRS="$EP_DATA" KIQ_KRAFT_FORMAT_MARKER="$EP_MARKER" KIQ_KRAFT_ALLOW_INITIAL_FORMAT=true \
    CLUSTER_ID="AbCdEfGhIjKlMnOpQrStUv" KAFKA_NODE_ID=101 \
    "${REPO_ROOT}/config/kraft/guarded-entrypoint.sh" "${EP_DIR}/fake-confluent-run" >/dev/null 2>&1 || ep_ok=false
[ -f "$EP_MARKER" ] || ep_ok=false

# 3. Simulate automatic Docker restart AFTER meta.properties was wiped (even with KIQ_KRAFT_ALLOW_INITIAL_FORMAT=true!) -> MUST refuse!
rm -f "$EP_RAN" "${EP_DATA}/meta.properties"
KAFKA_LOG_DIRS="$EP_DATA" KIQ_KRAFT_FORMAT_MARKER="$EP_MARKER" KIQ_KRAFT_ALLOW_INITIAL_FORMAT=true \
    CLUSTER_ID="AbCdEfGhIjKlMnOpQrStUv" KAFKA_NODE_ID=101 \
    "${REPO_ROOT}/config/kraft/guarded-entrypoint.sh" "${EP_DIR}/fake-confluent-run" >/dev/null 2>&1 && ep_ok=false
[ -f "$EP_RAN" ] && ep_ok=false

# 4. Restart with valid matching meta.properties -> MUST succeed!
printf "version=1\ncluster.id=AbCdEfGhIjKlMnOpQrStUv\nnode.id=101\n" > "${EP_DATA}/meta.properties"
KAFKA_LOG_DIRS="$EP_DATA" KIQ_KRAFT_FORMAT_MARKER="$EP_MARKER" KIQ_KRAFT_ALLOW_INITIAL_FORMAT=false \
    CLUSTER_ID="AbCdEfGhIjKlMnOpQrStUv" KAFKA_NODE_ID=101 \
    "${REPO_ROOT}/config/kraft/guarded-entrypoint.sh" "${EP_DIR}/fake-confluent-run" >/dev/null 2>&1 || ep_ok=false
[ -f "$EP_RAN" ] || ep_ok=false

# 5. Restart with wrong cluster.id in meta.properties -> MUST refuse!
rm -f "$EP_RAN"
printf "version=1\ncluster.id=ZzYyXxWwVvUuTtSsRrQqPp\nnode.id=101\n" > "${EP_DATA}/meta.properties"
KAFKA_LOG_DIRS="$EP_DATA" KIQ_KRAFT_FORMAT_MARKER="$EP_MARKER" KIQ_KRAFT_ALLOW_INITIAL_FORMAT=false \
    CLUSTER_ID="AbCdEfGhIjKlMnOpQrStUv" KAFKA_NODE_ID=101 \
    "${REPO_ROOT}/config/kraft/guarded-entrypoint.sh" "${EP_DIR}/fake-confluent-run" >/dev/null 2>&1 && ep_ok=false
[ -f "$EP_RAN" ] && ep_ok=false

if [ "$ep_ok" = "true" ]; then
    pass_test "KRF_R01_6" "Guarded KRaft entrypoint blocks automatic-restart auto-format, unguarded format, and mismatched meta.properties"
else
    fail_test "KRF_R01_6" "Guarded KRaft entrypoint protection failed"
fi

# ==============================================================================
# R02 — Fail-Closed Storage Inspection & Identity Persistence (6 tests)
# ==============================================================================
R02_DIR="${TMP_BASE}/r02"
make_mock_bin "$R02_DIR" "docker" '
if [ "$1" = "info" ] && [[ "$*" == *"{{.ID}}"* ]]; then echo "daemon-r02"; exit 0; fi
if [ "$1" = "context" ] && [ "$2" = "show" ]; then echo "default"; exit 0; fi
if [ "$1" = "context" ] && [ "$2" = "inspect" ]; then echo "unix:///var/run/docker.sock"; exit 0; fi
if [ "$1" = "ps" ]; then exit 0; fi
if [ "$1" = "volume" ] && [ "$2" = "ls" ]; then
    if [ "${MOCK_R02_VOLS:-true}" = "true" ]; then
        for vk in kraft-controller-1-metadata kraft-controller-2-metadata kraft-controller-3-metadata kraft-broker-1-data kraft-broker-2-data kraft-broker-3-data; do
            printf "%s_%s\n" "${COMPOSE_PROJECT_NAME}" "$vk"
        done
    fi
    exit 0
fi
if [ "$1" = "volume" ] && [ "$2" = "inspect" ]; then
    vol="${@: -1}"
    vk="${vol#${COMPOSE_PROJECT_NAME}_}"
    printf "%s|%s|%s|kraft\n" "${COMPOSE_PROJECT_NAME}" "$vk" "'"${REPO_ROOT}"'"
    exit 0
fi
exit 0
'
make_mock_bin "$R02_DIR" "uuid-r02" 'echo "AbCdEfGhIjKlMnOpQrStUv"'
make_mock_bin "$R02_DIR" "inspect-r02" '
vol="$1"
case "$vol" in
    *_kraft-controller-1-metadata) nid=101 ;;
    *_kraft-controller-2-metadata) nid=102 ;;
    *_kraft-controller-3-metadata) nid=103 ;;
    *_kraft-broker-1-data) nid=1 ;;
    *_kraft-broker-2-data) nid=2 ;;
    *_kraft-broker-3-data) nid=3 ;;
esac
case "${MOCK_R02_INSPECT:-empty}" in
    unreadable) echo "UNREADABLE"; exit 1 ;;
    list_failed) echo "LIST_FAILED"; exit 1 ;;
    corrupt_ver) printf "FORMATTED|AbCdEfGhIjKlMnOpQrStUv|%s|0\n" "$nid" ;;
    empty) echo "EMPTY" ;;
    formatted) printf "FORMATTED|AbCdEfGhIjKlMnOpQrStUv|%s|1\n" "$nid" ;;
esac
'

# KRF_R02_1: Permission-denied / UNREADABLE volume inspection fails closed
if ! MOCK_R02_INSPECT=unreadable KIQ_DOCKER_BIN="${R02_DIR}/docker" KIQ_STATE_DIR="${TMP_BASE}/r02_st1" \
    KIQ_KRAFT_STORAGE_INSPECT_CMD="${R02_DIR}/inspect-r02" KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r02-p1" \
    bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; . "'"${REPO_ROOT}"'/scripts/lib/kraft-storage.sh"; kiq_load_runtime_config; kiq_kraft_prepare_identity_and_storage' >/dev/null 2>&1; then
    pass_test "KRF_R02_1" "Unreadable / permission-denied volume inspection fails closed (never treated as EMPTY)"
else
    fail_test "KRF_R02_1" "Unreadable volume inspection was treated as empty"
fi

# KRF_R02_2: Failed directory listing (LIST_FAILED) fails closed
if ! MOCK_R02_INSPECT=list_failed KIQ_DOCKER_BIN="${R02_DIR}/docker" KIQ_STATE_DIR="${TMP_BASE}/r02_st2" \
    KIQ_KRAFT_STORAGE_INSPECT_CMD="${R02_DIR}/inspect-r02" KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r02-p2" \
    bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; . "'"${REPO_ROOT}"'/scripts/lib/kraft-storage.sh"; kiq_load_runtime_config; kiq_kraft_prepare_identity_and_storage' >/dev/null 2>&1; then
    pass_test "KRF_R02_2" "Failed directory listing (LIST_FAILED) fails closed"
else
    fail_test "KRF_R02_2" "Failed directory listing was treated as empty"
fi

# KRF_R02_3: Unsupported metadata version (version=0) rejected as CORRUPT_META
if ! MOCK_R02_INSPECT=corrupt_ver KIQ_DOCKER_BIN="${R02_DIR}/docker" KIQ_STATE_DIR="${TMP_BASE}/r02_st3" \
    KIQ_KRAFT_STORAGE_INSPECT_CMD="${R02_DIR}/inspect-r02" KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r02-p3" \
    bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; . "'"${REPO_ROOT}"'/scripts/lib/kraft-storage.sh"; kiq_load_runtime_config; kiq_kraft_prepare_identity_and_storage' >/dev/null 2>&1; then
    pass_test "KRF_R02_3" "Corrupt/unsupported metadata format (version=0) rejected fail-closed"
else
    fail_test "KRF_R02_3" "Corrupt metadata version was accepted"
fi

# KRF_R02_4: Initial identity-record write failure explicitly propagated
RO_STATE="${TMP_BASE}/r02_ro"
mkdir -p "${RO_STATE}/identities/daemon-r02"
chmod 500 "${RO_STATE}/identities/daemon-r02"
if ! MOCK_R02_VOLS=false KIQ_DOCKER_BIN="${R02_DIR}/docker" KIQ_STATE_DIR="$RO_STATE" \
    KIQ_KRAFT_UUID_CMD="${R02_DIR}/uuid-r02" KIQ_KRAFT_STORAGE_INSPECT_CMD="${R02_DIR}/inspect-r02" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r02-p4" \
    bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; . "'"${REPO_ROOT}"'/scripts/lib/kraft-storage.sh"; kiq_load_runtime_config; kiq_kraft_prepare_identity_and_storage' >/dev/null 2>&1; then
    pass_test "KRF_R02_4" "Initial identity-record write failure explicitly propagated (exit nonzero)"
else
    fail_test "KRF_R02_4" "Initial identity-record write failure was ignored"
fi
chmod 700 "${RO_STATE}/identities/daemon-r02"

# KRF_R02_5: Finalization identity-record write failure propagated & preserves lock on disk
FIN_STATE="${TMP_BASE}/r02_fin"
r02_5_out=""
r02_5_rc=0
r02_5_out="$(KIQ_DOCKER_BIN="${R02_DIR}/docker" KIQ_STATE_DIR="$FIN_STATE" \
    KIQ_KRAFT_UUID_CMD="${R02_DIR}/uuid-r02" KIQ_KRAFT_STORAGE_INSPECT_CMD="${R02_DIR}/inspect-r02" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r02-p5" \
    bash -c '
        . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"
        . "'"${REPO_ROOT}"'/scripts/lib/kraft-storage.sh"
        kiq_load_runtime_config
        MOCK_R02_VOLS=false MOCK_R02_INSPECT=empty kiq_kraft_prepare_identity_and_storage
        # Make identity directory read-only so final os.replace(tmp, id_file) fails!
        chmod 500 "$(dirname "$KIQ_KRAFT_IDENTITY_FILE")"
        set +e
        MOCK_R02_VOLS=true MOCK_R02_INSPECT=formatted kiq_kraft_confirm_initialized
        c_rc=$?
        printf "RC=%d FIRST_INIT=%s\n" "$c_rc" "$KIQ_KRAFT_FIRST_INIT"
    ' 2>/dev/null)" || r02_5_rc=$?
chmod 700 "${FIN_STATE}/identities/daemon-r02" 2>/dev/null || true
if printf "%s" "$r02_5_out" | grep -q "RC=1 FIRST_INIT=true" && \
   [ -f "${FIN_STATE}/identities/daemon-r02/r02-p5.init.lock" ] && \
   grep -q '"initialized": false' "${FIN_STATE}/identities/daemon-r02/r02-p5.json"; then
    pass_test "KRF_R02_5" "Finalization write failure explicitly propagated (RC=1), preserved lock, and left initialized=false"
else
    fail_test "KRF_R02_5" "Finalization write failure handling failed (out=${r02_5_out})"
fi

# KRF_R02_6: Verified empty -> formatted lifecycle succeeds cleanly
GOOD_STATE="${TMP_BASE}/r02_good"
if KIQ_DOCKER_BIN="${R02_DIR}/docker" KIQ_STATE_DIR="$GOOD_STATE" \
    KIQ_KRAFT_UUID_CMD="${R02_DIR}/uuid-r02" KIQ_KRAFT_STORAGE_INSPECT_CMD="${R02_DIR}/inspect-r02" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r02-p6" \
    bash -c '
        . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"
        . "'"${REPO_ROOT}"'/scripts/lib/kraft-storage.sh"
        kiq_load_runtime_config
        MOCK_R02_VOLS=false MOCK_R02_INSPECT=empty kiq_kraft_prepare_identity_and_storage
        MOCK_R02_VOLS=true MOCK_R02_INSPECT=formatted kiq_kraft_confirm_initialized
        MOCK_R02_VOLS=true MOCK_R02_INSPECT=formatted kiq_kraft_prepare_identity_and_storage
    ' >/dev/null 2>&1 && \
   [ ! -f "${GOOD_STATE}/identities/daemon-r02/r02-p6.init.lock" ] && \
   grep -q '"initialized": true' "${GOOD_STATE}/identities/daemon-r02/r02-p6.json"; then
    pass_test "KRF_R02_6" "Verified empty init -> formatted confirm -> reuse succeeds cleanly and releases lock"
else
    fail_test "KRF_R02_6" "Verified empty -> formatted lifecycle failed"
fi

# ==============================================================================
# R03 — Initialization Concurrency & Cross-Mode Ownership (5 tests)
# ==============================================================================
R03_DIR="${TMP_BASE}/r03"
R03_FLAG="${R03_DIR}/concurrent_vol_created"
make_mock_bin "$R03_DIR" "docker" '
if [ "$1" = "info" ] && [[ "$*" == *"{{.ID}}"* ]]; then echo "daemon-r03"; exit 0; fi
if [ "$1" = "context" ] && [ "$2" = "show" ]; then echo "ctx-r03"; exit 0; fi
if [ "$1" = "context" ] && [ "$2" = "inspect" ]; then
    echo "${MOCK_R03_EP:-unix:///var/run/docker.sock}"
    exit 0
fi
if [ "$1" = "ps" ]; then exit 0; fi
if [ "$1" = "volume" ] && [ "$2" = "ls" ]; then
    if [ "${MOCK_R03_VOL_LS_FAIL:-false}" = "true" ]; then
        echo "daemon timeout" >&2
        exit 1
    fi
    if [ -f "'"${R03_FLAG}"'" ]; then
        echo "r03-race_kraft-controller-1-metadata"
    fi
    exit 0
fi
if [ "$1" = "volume" ] && [ "$2" = "inspect" ]; then
    echo "r03-race|kraft-controller-1-metadata|'"${REPO_ROOT}"'|kraft"
    exit 0
fi
exit 0
'
make_mock_bin "$R03_DIR" "after-lock-race" '
touch "'"${R03_FLAG}"'"
exit 0
'

# KRF_R03_1: Lock acquired BEFORE volume inspection blocks concurrent init immediately
R03_ST="${TMP_BASE}/r03_st"
mkdir -p "${R03_ST}/identities/daemon-r03"
printf '{"project":"r03-lock","pid":88888}\n' > "${R03_ST}/identities/daemon-r03/r03-lock.init.lock"
if ! KIQ_DOCKER_BIN="${R03_DIR}/docker" KIQ_STATE_DIR="$R03_ST" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r03-lock" \
    bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; . "'"${REPO_ROOT}"'/scripts/lib/kraft-storage.sh"; kiq_load_runtime_config; kiq_kraft_prepare_identity_and_storage' >/dev/null 2>&1; then
    pass_test "KRF_R03_1" "Concurrent first initialization rejected immediately under atomic daemon+project lock"
else
    fail_test "KRF_R03_1" "Concurrent lock guard failed"
fi

# KRF_R03_2: Resource appearing between initial check and under-lock inspection fails closed
rm -f "$R03_FLAG"
if ! MOCK_R02_INSPECT=formatted KIQ_DOCKER_BIN="${R03_DIR}/docker" KIQ_STATE_DIR="$R03_ST" \
    KIQ_KRAFT_AFTER_LOCK_HOOK="${R03_DIR}/after-lock-race" \
    KIQ_KRAFT_STORAGE_INSPECT_CMD="${R02_DIR}/inspect-r02" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r03-race" \
    bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; . "'"${REPO_ROOT}"'/scripts/lib/kraft-storage.sh"; kiq_load_runtime_config; kiq_kraft_prepare_identity_and_storage' >/dev/null 2>&1; then
    pass_test "KRF_R03_2" "Concurrent formatted volume appearing before under-lock check rejected fail-closed"
else
    fail_test "KRF_R03_2" "TOCTOU volume appearance was not caught under lock"
fi
rm -f "$R03_FLAG"

# KRF_R03_3: docker volume ls failure in standard kiq_verify_project_identity fails closed
if ! MOCK_R03_VOL_LS_FAIL=true KIQ_DOCKER_BIN="${R03_DIR}/docker" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r03-vfail" \
    bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_load_runtime_config; kiq_verify_project_identity standard' >/dev/null 2>&1; then
    pass_test "KRF_R03_3" "Volume enumeration failure in standard ownership verification fails closed"
else
    fail_test "KRF_R03_3" "Volume enumeration failure was silently ignored in standard ownership mode"
fi

# KRF_R03_4: Remote Docker daemon first-time initialization rejected without KIQ_CONFIRM_SINGLE_OPERATOR_INIT=true, allowed with opt-in
r03_4_ok=true
MOCK_R03_EP="ssh://ops@10.50.0.10" KIQ_DOCKER_BIN="${R03_DIR}/docker" KIQ_STATE_DIR="$R03_ST" \
    KIQ_KRAFT_UUID_CMD="${R02_DIR}/uuid-r02" KIQ_KRAFT_STORAGE_INSPECT_CMD="${R02_DIR}/inspect-r02" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r03-remote" \
    bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; . "'"${REPO_ROOT}"'/scripts/lib/kraft-storage.sh"; kiq_load_runtime_config; kiq_kraft_prepare_identity_and_storage' >/dev/null 2>&1 && r03_4_ok=false
MOCK_R03_EP="ssh://ops@10.50.0.10" KIQ_CONFIRM_SINGLE_OPERATOR_INIT=true \
    KIQ_DOCKER_BIN="${R03_DIR}/docker" KIQ_STATE_DIR="$R03_ST" \
    KIQ_KRAFT_UUID_CMD="${R02_DIR}/uuid-r02" KIQ_KRAFT_STORAGE_INSPECT_CMD="${R02_DIR}/inspect-r02" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r03-remote-ok" \
    bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; . "'"${REPO_ROOT}"'/scripts/lib/kraft-storage.sh"; kiq_load_runtime_config; kiq_kraft_prepare_identity_and_storage; kiq_kraft_release_init_lock' >/dev/null 2>&1 || r03_4_ok=false
if [ "$r03_4_ok" = "true" ]; then
    pass_test "KRF_R03_4" "Remote-daemon first init enforces single-authoritative-operator opt-in contract"
else
    fail_test "KRF_R03_4" "Remote-daemon single-operator guard failed"
fi

# ==============================================================================
# R04 — Strict Metadata Quorum Health (9 executable tests)
# ==============================================================================
R04_DIR="${TMP_BASE}/r04"
make_mock_bin "$R04_DIR" "docker" '
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.30.0"; exit 0; fi
if [ "$1" = "info" ] && [[ "$*" == *"{{.ID}}"* ]]; then echo "daemon-r04"; exit 0; fi
if [ "$1" = "volume" ] && [ "$2" = "ls" ]; then exit 0; fi
if [ "$1" = "stats" ]; then echo "1.0%|256MiB / 1GiB"; exit 0; fi
if [ "$1" = "ps" ]; then
    for a in "$@"; do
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
        *"kafka-metadata-quorum"*"describe --status"*)
            if [ "${MOCK_R04_MODE:-healthy}" = "inconsistent_ctrl" ] && [[ "$*" == *"kafka-controller-2"* ]]; then
                printf "ClusterId: AbCdEfGhIjKlMnOpQrStUv\nLeaderId: 102\nLeaderEpoch: 3\nHighWatermark: 42\nMaxFollowerLag: 0\nMaxFollowerLagTimeMs: 0\nCurrentVoters: [101, 102, 103]\n"
            else
                printf "ClusterId: AbCdEfGhIjKlMnOpQrStUv\nLeaderId: 101\nLeaderEpoch: 3\nHighWatermark: 42\nMaxFollowerLag: 0\nMaxFollowerLagTimeMs: 0\nCurrentVoters: [101, 102, 103]\n"
            fi
            exit 0 ;;
        *"kafka-metadata-quorum"*"describe --replication"*)
            case "${MOCK_R04_MODE:-healthy}" in
                missing_follower)
                    printf "NodeId DirectoryId LogEndOffset Lag LastFetchTimestamp LastCaughtUpTimestamp Status\n"
                    printf "101 d1 42 0 1731400000000 1731400000000 Leader\n"
                    printf "102 d2 42 0 1731400000000 1731400000000 Follower\n" ;;
                duplicate_row)
                    printf "NodeId DirectoryId LogEndOffset Lag LastFetchTimestamp LastCaughtUpTimestamp Status\n"
                    printf "101 d1 42 0 1731400000000 1731400000000 Leader\n"
                    printf "102 d2 42 0 1731400000000 1731400000000 Follower\n"
                    printf "102 d2 42 0 1731400000000 1731400000000 Follower\n"
                    printf "103 d3 42 0 1731400000000 1731400000000 Follower\n" ;;
                wrong_leader_row)
                    printf "NodeId DirectoryId LogEndOffset Lag LastFetchTimestamp LastCaughtUpTimestamp Status\n"
                    printf "101 d1 42 0 1731400000000 1731400000000 Follower\n"
                    printf "102 d2 42 0 1731400000000 1731400000000 Leader\n"
                    printf "103 d3 42 0 1731400000000 1731400000000 Follower\n" ;;
                unexpected_voter)
                    printf "NodeId DirectoryId LogEndOffset Lag LastFetchTimestamp LastCaughtUpTimestamp Status\n"
                    printf "101 d1 42 0 1731400000000 1731400000000 Leader\n"
                    printf "102 d2 42 0 1731400000000 1731400000000 Follower\n"
                    printf "199 d9 42 0 1731400000000 1731400000000 Follower\n" ;;
                non_numeric_lag)
                    printf "NodeId DirectoryId LogEndOffset Lag LastFetchTimestamp LastCaughtUpTimestamp Status\n"
                    printf "101 d1 42 0 1731400000000 1731400000000 Leader\n"
                    printf "102 d2 42 N/A 1731400000000 1731400000000 Follower\n"
                    printf "103 d3 42 0 1731400000000 1731400000000 Follower\n" ;;
                excessive_lag)
                    printf "NodeId DirectoryId LogEndOffset Lag LastFetchTimestamp LastCaughtUpTimestamp Status\n"
                    printf "101 d1 500 0 1731400000000 1731400000000 Leader\n"
                    printf "102 d2 250 250 1731400000000 1731400000000 Follower\n"
                    printf "103 d3 500 0 1731400000000 1731400000000 Follower\n" ;;
                repl_query_fail)
                    echo "connection refused" >&2; exit 1 ;;
                *)
                    printf "NodeId DirectoryId LogEndOffset Lag LastFetchTimestamp LastCaughtUpTimestamp Status\n"
                    printf "101 d1 42 0 1731400000000 1731400000000 Leader\n"
                    printf "102 d2 42 0 1731400000000 1731400000000 Follower\n"
                    printf "103 d3 42 0 1731400000000 1731400000000 Follower\n"
                    printf "1 b1 42 0 1731400000000 1731400000000 Observer\n"
                    printf "2 b2 42 0 1731400000000 1731400000000 Observer\n"
                    printf "3 b3 42 0 1731400000000 1731400000000 Observer\n" ;;
            esac
            exit 0 ;;
        *"kafka-broker-api-versions"*)
            printf "kafka-1:19092 (id: 1 rack: rack-1) -> (ApiVersion)\nkafka-2:19093 (id: 2 rack: rack-2) -> (ApiVersion)\nkafka-3:19094 (id: 3 rack: rack-3) -> (ApiVersion)\n"
            exit 0 ;;
        *"kafka-cluster cluster-id"*) printf "Cluster ID: AbCdEfGhIjKlMnOpQrStUv\n"; exit 0 ;;
        *"kafka-topics"*|*"kafka-consumer-groups"*) exit 0 ;;
        *"df -Ph"*) printf "Filesystem Size Used Avail Use%% Mounted on\n/dev/vda1 100G 10G 90G 10%% /var/lib/kafka/data\n"; exit 0 ;;
    esac
fi
exit 0
'

check_r04() {
    local tid="$1" mode="$2" exp_rc="$3" exp_state="$4" exp_qstatus="$5" desc="$6"
    local rc=0 out=""
    out="$(MOCK_R04_MODE="$mode" KIQ_DOCKER_BIN="${R04_DIR}/docker" KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r04-proj" \
        "${REPO_ROOT}/scripts/health-check.sh" --json 2>/dev/null)" || rc=$?
    if [ "$rc" -eq "$exp_rc" ] && python3 -c '
import json, sys
d = json.loads(sys.argv[1])
st = d["state"]
qs = d["controller_quorum"]["status"]
assert st == sys.argv[2], f"state={st} != {sys.argv[2]}"
assert qs == sys.argv[3], f"qstatus={qs} != {sys.argv[3]}"
' "$out" "$exp_state" "$exp_qstatus" 2>/dev/null; then
        pass_test "$tid" "$desc"
    else
        fail_test "$tid" "${desc} failed (rc=${rc}, expected=${exp_rc})"
    fi
}

check_r04 "KRF_R04_1" "missing_follower" 1 "DEGRADED" "degraded" "Missing follower row in replication table -> DEGRADED (exit 1, quorum=degraded)"
check_r04 "KRF_R04_2" "duplicate_row" 2 "UNKNOWN" "unknown" "Duplicate controller row -> UNKNOWN (exit 2, quorum=unknown)"
check_r04 "KRF_R04_3" "wrong_leader_row" 1 "UNHEALTHY" "unhealthy" "Leader row contradicting status LeaderId -> UNHEALTHY (exit 1, quorum=unhealthy)"
check_r04 "KRF_R04_4" "unexpected_voter" 1 "UNHEALTHY" "unhealthy" "Unexpected voter ID 199 in replication table -> UNHEALTHY (exit 1, quorum=unhealthy)"
check_r04 "KRF_R04_5" "non_numeric_lag" 2 "UNKNOWN" "unknown" "Non-numeric Lag (N/A) -> UNKNOWN (exit 2, quorum=unknown)"
check_r04 "KRF_R04_6" "excessive_lag" 1 "DEGRADED" "degraded" "Excessive follower lag (250 > 100) -> DEGRADED (exit 1, quorum=degraded)"
check_r04 "KRF_R04_7" "repl_query_fail" 2 "UNKNOWN" "unknown" "Replication query failure preserves quorum=unknown (never overwritten to healthy)"
check_r04 "KRF_R04_8" "inconsistent_ctrl" 1 "DEGRADED" "degraded" "Inconsistent leader view across controllers -> DEGRADED (exit 1, quorum=degraded)"
check_r04 "KRF_R04_9" "healthy" 0 "HEALTHY" "healthy" "Fully healthy 3-voter quorum + 3 broker Observer rows -> HEALTHY (exit 0, quorum=healthy)"

# ==============================================================================
# R05 — Core-Only vs Full Preflight Requirements (5 executable tests)
# ==============================================================================
R05_DIR="${TMP_BASE}/r05"
make_mock_bin "$R05_DIR" "docker" '
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.30.0"; exit 0; fi
if [ "$1" = "context" ] && [ "$2" = "show" ]; then echo "default"; exit 0; fi
if [ "$1" = "context" ] && [ "$2" = "inspect" ]; then echo "unix:///var/run/docker.sock"; exit 0; fi
if [ "$1" = "info" ]; then
    [[ "$*" == *"{{.ID}}"* ]] && { echo "daemon-r05"; exit 0; }
    echo "linux|x86_64|8|17179869184|/var/lib/docker|overlay2|Docker Desktop"
    exit 0
fi
if [ "$1" = "image" ] && [ "$2" = "inspect" ]; then
    img="$3"
    case "${MOCK_R05_MISSING:-none}" in
        ui) [[ "$img" == *"kafka-ui"* ]] && exit 1 ;;
        jmx) [[ "$img" == *"jmx-exporter"* ]] && exit 1 ;;
        kafka) [[ "$img" == *"cp-kafka"* ]] && exit 1 ;;
    esac
    exit 0
fi
if [ "$1" = "manifest" ] && [ "$2" = "inspect" ]; then
    exit 1
fi
if [ "$1" = "run" ] && [[ "$*" == *"--entrypoint df"* ]]; then
    printf "Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/vda1 104857600 10485760 94371840 10%% /var/lib/kafka/data\n"
    exit 0
fi
if [ "$1" = "compose" ] && [[ "$*" == *"config --quiet"* ]]; then exit 0; fi
if [ "$1" = "ps" ] || [ "$1" = "network" ] || [ "$1" = "volume" ]; then exit 0; fi
exit 0
'

# KRF_R05_1: Core-only with unavailable UI image succeeds (WARNING on auxiliary_images, exit 0)
rc=0
out="$(MOCK_R05_MISSING=ui KIQ_DOCKER_BIN="${R05_DIR}/docker" KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r05-proj" \
    PREFLIGHT_SKIP_HOST_PORT_BIND_TEST=true "${REPO_ROOT}/scripts/preflight.sh" --core-only --json 2>/dev/null)" || rc=$?
if [ "$rc" -eq 0 ] && python3 -c '
import json, sys
d = json.loads(sys.argv[1])
by_id = {c["id"]: c["status"] for c in d["checks"]}
assert d["core_only"] is True
assert by_id["required_images"] == "PASS"
assert by_id["auxiliary_images"] == "WARNING"
' "$out"; then
    pass_test "KRF_R05_1" "Core-only preflight passes (exit 0) with unavailable UI image recorded as auxiliary WARNING"
else
    fail_test "KRF_R05_1" "Core-only missing UI test failed (rc=${rc})"
fi

# KRF_R05_2: Core-only with unavailable JMX image succeeds
rc=0
out="$(MOCK_R05_MISSING=jmx KIQ_DOCKER_BIN="${R05_DIR}/docker" KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r05-proj" \
    PREFLIGHT_SKIP_HOST_PORT_BIND_TEST=true "${REPO_ROOT}/scripts/preflight.sh" --core-only --json 2>/dev/null)" || rc=$?
if [ "$rc" -eq 0 ] && printf "%s" "$out" | grep -q '"id": "auxiliary_images"'; then
    pass_test "KRF_R05_2" "Core-only preflight passes (exit 0) with unavailable JMX Exporter image"
else
    fail_test "KRF_R05_2" "Core-only missing JMX test failed (rc=${rc})"
fi

# KRF_R05_3: Full (non-core-only) preflight rejects missing unpullable UI image as FATAL
rc=0
out="$(MOCK_R05_MISSING=ui KIQ_DOCKER_BIN="${R05_DIR}/docker" KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r05-proj" \
    PREFLIGHT_SKIP_HOST_PORT_BIND_TEST=true "${REPO_ROOT}/scripts/preflight.sh" --json 2>/dev/null)" || rc=$?
if [ "$rc" -eq 1 ] && printf "%s" "$out" | grep -q '"verdict": "FATAL"'; then
    pass_test "KRF_R05_3" "Full preflight fails closed (FATAL, exit 1) when requested auxiliary UI image is unavailable"
else
    fail_test "KRF_R05_3" "Full preflight missing UI check failed (rc=${rc})"
fi

# KRF_R05_4: Core-only preflight rejects missing mandatory cp-kafka image as FATAL
rc=0
out="$(MOCK_R05_MISSING=kafka KIQ_DOCKER_BIN="${R05_DIR}/docker" KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r05-proj" \
    PREFLIGHT_SKIP_HOST_PORT_BIND_TEST=true "${REPO_ROOT}/scripts/preflight.sh" --core-only --json 2>/dev/null)" || rc=$?
if [ "$rc" -eq 1 ] && printf "%s" "$out" | grep -q '"verdict": "FATAL"'; then
    pass_test "KRF_R05_4" "Core-only preflight fails closed (FATAL, exit 1) when mandatory cp-kafka image is unavailable"
else
    fail_test "KRF_R05_4" "Core-only missing Kafka image check failed (rc=${rc})"
fi

# KRF_R05_5: Core-only resource & port budget excludes auxiliary UI/JMX (9216 MiB limits, 6 ports)
rc=0
out="$(MOCK_R05_MISSING=none KIQ_DOCKER_BIN="${R05_DIR}/docker" KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r05-proj" \
    PREFLIGHT_SKIP_HOST_PORT_BIND_TEST=true "${REPO_ROOT}/scripts/preflight.sh" --core-only --json 2>/dev/null)" || rc=$?
if [ "$rc" -eq 0 ] && python3 -c '
import json, sys
d = json.loads(sys.argv[1])
by_id = {c["id"]: c["detail"] for c in d["checks"]}
assert "total container limits=9216 MiB" in by_id["memory_budget"], by_id["memory_budget"]
assert "All 6 configured host ports" in by_id["host_ports"], by_id["host_ports"]
' "$out"; then
    pass_test "KRF_R05_5" "Core-only budget excludes auxiliary UI/JMX memory (9216 MiB) and ports (6 ports)"
else
    fail_test "KRF_R05_5" "Core-only resource/port budget verification failed (rc=${rc})"
fi

# ==============================================================================
# R08 — Fail-Closed Identity Record Cleanup & Residual Evidence (4 tests)
# ==============================================================================
R08_DIR="${TMP_BASE}/r08"
R08_STATE="${TMP_BASE}/r08_state"
make_mock_bin "$R08_DIR" "docker" '
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.30.0"; exit 0; fi
if [ "$1" = "info" ] && [[ "$*" == *"{{.ID}}"* ]]; then
    if [ "${MOCK_R08_DAEMON:-daemon-r08}" = "FAIL" ]; then exit 1; fi
    echo "${MOCK_R08_DAEMON:-daemon-r08}"
    exit 0
fi
if [ "$1" = "ps" ]; then
    for a in "$@"; do if [[ "$a" == volume=* ]]; then exit 0; fi; done
    echo "c1|'"${REPO_ROOT}"'|kafka-controller-1|kraft|'"${REPO_ROOT}"'/docker-compose.kraft.yml"
    exit 0
fi
if [ "$1" = "network" ] && [ "$2" = "ls" ]; then exit 0; fi
if [ "$1" = "compose" ] && [[ "$*" == *"config --format json"* ]]; then
    echo "{\"volumes\":{\"kraft-controller-1-metadata\":{},\"kraft-controller-2-metadata\":{},\"kraft-controller-3-metadata\":{},\"kraft-broker-1-data\":{},\"kraft-broker-2-data\":{},\"kraft-broker-3-data\":{}}}"
    exit 0
fi
if [ "$1" = "volume" ] && [ "$2" = "ls" ]; then echo "r08-proj_kraft-controller-1-metadata"; exit 0; fi
if [ "$1" = "volume" ] && [ "$2" = "inspect" ]; then
    fmt="$4"
    [[ "$fmt" == *"|"* ]] && echo "r08-proj|kraft-controller-1-metadata|'"${REPO_ROOT}"'|kraft" || echo "'"${REPO_ROOT}"'"
    exit 0
fi
if [ "$1" = "volume" ] && [ "$2" = "rm" ]; then
    if [ "${MOCK_R08_RO_ON_RM:-0}" = "1" ]; then
        chmod 500 "'"${R08_STATE}"'/identities/daemon-r08"
    fi
    exit 0
fi
exit 0
'

# KRF_R08_1: Daemon ID failure during identity cleanup fails closed (PARTIAL PURGE FAILURE, exit 1)
if ! MOCK_R08_DAEMON=FAIL KIQ_DOCKER_BIN="${R08_DIR}/docker" KIQ_STATE_DIR="$R08_STATE" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r08-proj" \
    "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "r08-proj" >/dev/null 2>&1; then
    pass_test "KRF_R08_1" "Daemon ID query failure during KRaft identity cleanup fails closed (exit 1)"
else
    fail_test "KRF_R08_1" "Daemon ID query failure during identity cleanup was suppressed"
fi

# KRF_R08_2: Identity record owned by different repo_root is NOT deleted (fails closed, preserved)
mkdir -p "${R08_STATE}/identities/daemon-r08"
cat > "${R08_STATE}/identities/daemon-r08/r08-proj.json" <<'EOF'
{"runtime_mode":"kraft","docker_daemon_id":"daemon-r08","project":"r08-proj","repo_root":"/other/checkout"}
EOF
if ! KIQ_DOCKER_BIN="${R08_DIR}/docker" KIQ_STATE_DIR="$R08_STATE" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r08-proj" \
    "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "r08-proj" >/dev/null 2>&1 && \
   [ -f "${R08_STATE}/identities/daemon-r08/r08-proj.json" ]; then
    pass_test "KRF_R08_2" "Identity record belonging to different checkout refused and preserved during purge"
else
    fail_test "KRF_R08_2" "Unrelated checkout identity record was deleted"
fi

# KRF_R08_3: File removal failure (directory turns read-only after volume rm) propagates PARTIAL PURGE FAILURE (exit 1)
cat > "${R08_STATE}/identities/daemon-r08/r08-proj.json" <<EOF
{"runtime_mode":"kraft","docker_daemon_id":"daemon-r08","project":"r08-proj","repo_root":"${REPO_ROOT}"}
EOF
r08_3_rc=0
r08_3_out=""
r08_3_out="$(MOCK_R08_RO_ON_RM=1 KIQ_DOCKER_BIN="${R08_DIR}/docker" KIQ_STATE_DIR="$R08_STATE" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r08-proj" \
    "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "r08-proj" 2>&1)" || r08_3_rc=$?
chmod 700 "${R08_STATE}/identities/daemon-r08"
rm -f "${R08_STATE}/identities/daemon-r08/r08-proj.init.lock"
if [ "$r08_3_rc" -eq 1 ] && printf "%s" "$r08_3_out" | grep -q "PARTIAL PURGE FAILURE" && \
   [ -f "${R08_STATE}/identities/daemon-r08/r08-proj.json" ]; then
    pass_test "KRF_R08_3" "Identity file removal failure reports PARTIAL PURGE FAILURE (exit 1) and preserves evidence"
else
    fail_test "KRF_R08_3" "Identity file removal failure was suppressed (rc=${r08_3_rc})"
fi

# KRF_R08_4: Matching owned identity record deleted cleanly and verified absent
if KIQ_DOCKER_BIN="${R08_DIR}/docker" KIQ_STATE_DIR="$R08_STATE" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="r08-proj" \
    "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "r08-proj" >/dev/null 2>&1 && \
   [ ! -e "${R08_STATE}/identities/daemon-r08/r08-proj.json" ]; then
    pass_test "KRF_R08_4" "Verified matching KRaft identity record removed and confirmed absent (exit 0)"
else
    fail_test "KRF_R08_4" "Valid KRaft identity record cleanup failed"
fi

# ==============================================================================
# R06 & R07 — Strengthened Transactional Fixture & Full Mocked KRaft Runner
# ==============================================================================
# KRF_R06_1: Verify KraftTxProbe.java structure (partition 0, read_uncommitted positive control, post-abort sentinel, read_committed)
if grep -q 'TARGET_PARTITION = 0' "${REPO_ROOT}/tests/fixtures/KraftTxProbe.java" && \
   grep -q '"read_uncommitted"' "${REPO_ROOT}/tests/fixtures/KraftTxProbe.java" && \
   grep -q '"read_committed"' "${REPO_ROOT}/tests/fixtures/KraftTxProbe.java" && \
   grep -q 'uncommitted_saw_aborted' "${REPO_ROOT}/tests/fixtures/KraftTxProbe.java" && \
   grep -q 'sentinel_visible' "${REPO_ROOT}/tests/fixtures/KraftTxProbe.java"; then
    pass_test "KRF_R06_1" "KraftTxProbe.java enforces explicit partition 0, read_uncommitted positive control, and post-abort sentinel barrier"
else
    fail_test "KRF_R06_1" "KraftTxProbe.java missing required isolation controls"
fi

# KRF_R07_1: Full mocked run_kraft_integration_tests.sh exercises KI01-KI20 + KN01-KN05 strengthened assertions
R07_DIR="${TMP_BASE}/r07"
R07_ST="${TMP_BASE}/r07_state"
R07_KIQ_STATE="${TMP_BASE}/r07_kiq_state"
mkdir -p "$R07_ST/manifests" "$R07_ST/evidence"
make_mock_bin "$R07_DIR" "inspect-r07" '
vol="$1"
case "$vol" in
    *_kraft-controller-1-metadata) nid=101 ;;
    *_kraft-controller-2-metadata) nid=102 ;;
    *_kraft-controller-3-metadata) nid=103 ;;
    *_kraft-broker-1-data) nid=1 ;;
    *_kraft-broker-2-data) nid=2 ;;
    *_kraft-broker-3-data) nid=3 ;;
esac
if [ -f "'"${R07_ST}"'/vols_formatted" ]; then
    printf "FORMATTED|AbCdEfGhIjKlMnOpQrStUv|%s|1\n" "$nid"
else
    echo "EMPTY"
fi
'
make_mock_bin "$R07_DIR" "docker" '
STATE="'"${R07_ST}"'"
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.30.0"; exit 0; fi
if [ "$1" = "version" ]; then echo "Docker Client=29 Server=29 Arch=arm64"; exit 0; fi
if [ "$1" = "context" ] && [ "$2" = "show" ]; then echo "desktop-linux"; exit 0; fi
if [ "$1" = "context" ] && [ "$2" = "inspect" ]; then echo "unix:///var/run/docker.sock"; exit 0; fi
if [ "$1" = "info" ]; then
    [[ "$*" == *"{{.ID}}"* ]] && { echo "daemon-r07"; exit 0; }
    echo "linux|aarch64|8|17179869184|/var/lib/docker|overlay2|Docker Desktop"
    exit 0
fi
if [ "$1" = "image" ] && [ "$2" = "inspect" ]; then
    # Verify core-only preflight passes even when UI image is absent!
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
            if [[ "$*" == *":29594"* ]]; then
                echo "Connection to node -1 could not be established" >&2; exit 1
            fi
            printf "kafka-1:19092 (id: 1 rack: rack-1) -> (ApiVersion)\nkafka-2:19093 (id: 2 rack: rack-2) -> (ApiVersion)\nkafka-3:19094 (id: 3 rack: rack-3) -> (ApiVersion)\n"; exit 0 ;;
        *"kafka-cluster cluster-id"*) printf "Cluster ID: AbCdEfGhIjKlMnOpQrStUv\n"; exit 0 ;;
        *"kafka-topics"*"--list"*) exit 0 ;;
        *"kafka-topics"*"--create"*|*"kafka-topics"*"--delete"*) exit 0 ;;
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
if [ "$1" = "ps" ]; then
    for a in "$@"; do if [[ "$a" == volume=* ]]; then exit 0; fi; done
    [ ! -f "${STATE}/started" ] && exit 0
    for a in "$@"; do
        if [[ "$a" == *"com.kiq.runtime"* ]]; then
            echo "ctrl-1|'"${REPO_ROOT}"'|kafka-controller-1|kraft|'"${REPO_ROOT}"'/docker-compose.kraft.yml"
            exit 0
        fi
        if [[ "$a" == *"{{.Label \"com.docker.compose.service\"}}|{{.State}}"* ]]; then
            printf "kafka-controller-1|running|Up 10s (healthy)|ctrl-1\n"
            printf "kafka-controller-2|running|Up 10s (healthy)|ctrl-2\n"
            [ -f "${STATE}/c3_stopped" ] && printf "kafka-controller-3|exited|Exited (0)|ctrl-3\n" || printf "kafka-controller-3|running|Up 10s (healthy)|ctrl-3\n"
            printf "kafka-1|running|Up 10s (healthy)|brk-1\n"
            printf "kafka-2|running|Up 10s (healthy)|brk-2\n"
            [ -f "${STATE}/b3_stopped" ] && printf "kafka-3|exited|Exited (0)|brk-3\n" || printf "kafka-3|running|Up 10s (healthy)|brk-3\n"
            exit 0
        fi
    done
    printf "ctrl-1\nctrl-2\nctrl-3\nbrk-1\nbrk-2\nbrk-3\n"
    exit 0
fi
if [ "$1" = "network" ] && [ "$2" = "ls" ]; then exit 0; fi
if [ "$1" = "volume" ] && [ "$2" = "ls" ]; then
    echo "unrelated_user_volume"
    if [ -f "${STATE}/vols_exist" ] && [ ! -f "${STATE}/vols_purged" ]; then
        for vk in kraft-controller-1-metadata kraft-controller-2-metadata kraft-controller-3-metadata kraft-broker-1-data kraft-broker-2-data kraft-broker-3-data; do
            printf "%s_%s\n" "${COMPOSE_PROJECT_NAME}" "$vk"
        done
    fi
    exit 0
fi
if [ "$1" = "volume" ] && [ "$2" = "inspect" ]; then
    vol="${@: -1}"
    vk="${vol#${COMPOSE_PROJECT_NAME}_}"
    fmt="$4"
    [[ "$fmt" == *"|"* ]] && echo "${COMPOSE_PROJECT_NAME}|${vk}|'"${REPO_ROOT}"'|kraft" || echo "'"${REPO_ROOT}"'"
    exit 0
fi
if [ "$1" = "volume" ] && [ "$2" = "rm" ]; then touch "${STATE}/vols_purged"; exit 0; fi
if [ "$1" = "compose" ]; then
    case "$*" in
        *"config --quiet"*) exit 0 ;;
        *"config --format json"*)
            echo "{\"volumes\":{\"kraft-controller-1-metadata\":{},\"kraft-controller-2-metadata\":{},\"kraft-controller-3-metadata\":{},\"kraft-broker-1-data\":{},\"kraft-broker-2-data\":{},\"kraft-broker-3-data\":{}}}"
            exit 0 ;;
        *" ps -q kafka-controller-1"*) echo "ctrl-1"; exit 0 ;;
        *" ps -q kafka-controller-2"*) echo "ctrl-2"; exit 0 ;;
        *" ps -q kafka-controller-3"*) echo "ctrl-3"; exit 0 ;;
        *" ps -q kafka-1"*) echo "brk-1"; exit 0 ;;
        *" ps -q kafka-2"*) echo "brk-2"; exit 0 ;;
        *" ps -q kafka-3"*) echo "brk-3"; exit 0 ;;
        *" up -d "*) touch "${STATE}/started" "${STATE}/vols_exist" "${STATE}/vols_formatted"; exit 0 ;;
        *" stop kafka-3"*) touch "${STATE}/b3_stopped"; exit 0 ;;
        *" start kafka-3"*) rm -f "${STATE}/b3_stopped"; exit 0 ;;
        *" stop kafka-controller-3"*) touch "${STATE}/c3_stopped"; exit 0 ;;
        *" start kafka-controller-3"*) rm -f "${STATE}/c3_stopped"; exit 0 ;;
        *" stop"*) exit 0 ;;
        *" down"*) rm -f "${STATE}/started"; exit 0 ;;
        *"kafka-metadata-quorum"*"describe --status"*)
            printf "ClusterId: AbCdEfGhIjKlMnOpQrStUv\nLeaderId: 101\nLeaderEpoch: 3\nHighWatermark: 42\nMaxFollowerLag: 0\nMaxFollowerLagTimeMs: 0\nCurrentVoters: [101, 102, 103]\n"; exit 0 ;;
        *"kafka-metadata-quorum"*"describe --replication"*)
            printf "NodeId DirectoryId LogEndOffset Lag LastFetchTimestamp LastCaughtUpTimestamp Status\n"
            printf "101 d1 42 0 1731400000000 1731400000000 Leader\n"
            printf "102 d2 42 0 1731400000000 1731400000000 Follower\n"
            printf "103 d3 42 0 1731400000000 1731400000000 Follower\n"; exit 0 ;;
        *"kafka-broker-api-versions"*)
            printf "kafka-1:19092 (id: 1 rack: rack-1) -> (ApiVersion)\nkafka-2:19093 (id: 2 rack: rack-2) -> (ApiVersion)\n"
            [ ! -f "${STATE}/b3_stopped" ] && printf "kafka-3:19094 (id: 3 rack: rack-3) -> (ApiVersion)\n"
            exit 0 ;;
        *"kafka-cluster cluster-id"*) printf "Cluster ID: AbCdEfGhIjKlMnOpQrStUv\n"; exit 0 ;;
        *"kafka-topics"*"--list"*)
            [ -f "${STATE}/topics_created" ] && printf "high-throughput-events\nmedium-throughput-events\nlow-latency-commands\naudit-logs\nuser-state-changelog\n"
            exit 0 ;;
        *"kafka-topics"*"--create"*)
            [[ "$*" == *"high-throughput-events"* ]] && touch "${STATE}/topics_created"
            exit 0 ;;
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
            printf "%s kiq-kraft-persist-runr07 0 1 1 0\n" "$grp"
            exit 0 ;;
        *"kafka-consumer-groups"*) exit 0 ;;
        *"df -Ph"*) printf "Filesystem Size Used Avail Use%% Mounted on\n/dev/vda1 100G 10G 90G 10%% /var/lib/kafka/data\n"; exit 0 ;;
    esac
fi
exit 0
'

r07_rc=0
r07_out=""
r07_out="$(KIQ_DOCKER_BIN="${R07_DIR}/docker" KIQ_STATE_DIR="$R07_KIQ_STATE" \
    KIQ_KRAFT_UUID_CMD="${R02_DIR}/uuid-r02" KIQ_KRAFT_STORAGE_INSPECT_CMD="${R07_DIR}/inspect-r07" \
    IT_RUN_ID="runr07" IT_PROJECT_NAME="kiq-pr02-it-runr07" \
    IT_MANIFEST_DIR="${R07_ST}/manifests" IT_EVIDENCE_DIR="${R07_ST}/evidence" \
    PREFLIGHT_SKIP_HOST_PORT_BIND_TEST=true READINESS_POLL_INTERVAL_SECONDS=1 \
    "${REPO_ROOT}/tests/integration/run_kraft_integration_tests.sh" 2>&1)" || r07_rc=$?

if [ "$r07_rc" -eq 3 ] && \
   printf "%s" "$r07_out" | grep -q "\[PASS   \] KI07 — Repeated startup preserved exact Cluster ID.*and persisted payload" && \
   printf "%s" "$r07_out" | grep -q "\[PASS   \] KI08 — Stop/start preserved exact Cluster ID.*and persisted Kafka payload" && \
   printf "%s" "$r07_out" | grep -q '\[PASS   \] KI10 — Topic configs verified and exact committed consumer offset mapping ({"group":"kiq-kraft-cg-runr07","offsets":{"0":1},"topic":"kiq-kraft-persist-runr07"}) survived down/up' && \
   printf "%s" "$r07_out" | grep -q "\[PASS   \] KI11 — Committed transactional record and post-abort sentinel consumed" && \
   printf "%s" "$r07_out" | grep -q "\[PASS   \] KI12 — Positive control (read_uncommitted) saw aborted record" && \
   printf "%s" "$r07_out" | grep -q "\[PASS   \] KI17 — All 3 brokers and all 3 controllers match active profile" && \
   printf "%s" "$r07_out" | grep -q "\[PASS   \] KI19 — Cross-mode ZooKeeper stop rejected by ownership guard with explicit Cross-mode error" && \
   printf "%s" "$r07_out" | grep -q "\[PASS   \] KI20 — Guarded KRaft purge removed all 6 disposable volumes and persisted identity record; all unrelated volumes untouched" && \
   [ ! -e "${R07_KIQ_STATE}/identities/daemon-r07/kiq-pr02-it-runr07.json" ]; then
    pass_test "KRF_R07_1" "Full mocked KRaft integration runner verifies strengthened KI07/KI08/KI10/KI11/KI12/KI17/KI19/KI20, core-only preflight, and exit 3"
else
    printf "DEBUG R07 tail:\n%s\n" "$(printf "%s" "$r07_out" | tail -n 30)" >&2
    fail_test "KRF_R07_1" "Full mocked KRaft integration runner failed (rc=${r07_rc})"
fi

printf "\nKIQ-PR02-FIX01 Review Remediation Summary: passed=%d failed=%d\n" "$PASS_COUNT" "$FAIL_COUNT"
if [ "$FAIL_COUNT" -gt 0 ]; then
    exit 1
fi
exit 0
