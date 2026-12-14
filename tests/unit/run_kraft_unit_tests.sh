#!/usr/bin/env bash
# ==============================================================================
# KIQ-PR02 — Modern KRaft Architecture Unit Regression Suite (KU01-KU24)
#
# Executable regression tests exercising real failure paths (not source greps)
# for every mandatory unit requirement in KIQ-PR02.
# Mocked tests verify script safety and fail-closed contracts; they are NOT
# reported as real Kafka runtime qualification evidence.
# ==============================================================================

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TMP_BASE="$(mktemp -d "${TMPDIR:-/tmp}/kiq-pr02-unit.XXXXXX")"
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

printf "=== KIQ-PR02 KRaft Unit Regression Tests (KU01-KU24) ===\n"

# ------------------------------------------------------------------------------
# KU01: Default omitted mode preserves ZooKeeper behavior
# ------------------------------------------------------------------------------
out="$(env -i PATH="$PATH" HOME="$HOME" bash -c '
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"
    kiq_load_runtime_config
    kiq_validate_config
    printf "%s|%s|%s|%s|%d\n" "$KAFKA_RUNTIME" "$COMPOSE_PROJECT_NAME" "$KIQ_EFFECTIVE_KAFKA_VERSION" "$(basename "$KIQ_COMPOSE_FILE")" "$(printf "%s\n" $KIQ_EXPECTED_VOLUME_KEYS | wc -l | tr -d " ")"
')"
if [ "$out" = "zookeeper|kafka-prod-cluster|7.5.0|docker-compose.yml|9" ]; then
    pass_test "KU01" "Default omitted mode preserves ZooKeeper behavior (kafka-prod-cluster, 7.5.0, docker-compose.yml, 9 vols)"
else
    fail_test "KU01" "Default mode drifted: ${out}"
fi

# ------------------------------------------------------------------------------
# KU02: Explicit KRaft mode selects docker-compose.kraft.yml, 8.2.5, distinct project
# ------------------------------------------------------------------------------
out="$(env -i PATH="$PATH" HOME="$HOME" KAFKA_RUNTIME=kraft bash -c '
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"
    kiq_load_runtime_config
    kiq_validate_config
    printf "%s|%s|%s|%s|%s|%d\n" "$KAFKA_RUNTIME" "$COMPOSE_PROJECT_NAME" "$KIQ_EFFECTIVE_KAFKA_VERSION" "$(basename "$KIQ_COMPOSE_FILE")" "$SUBNET" "$(printf "%s\n" $KIQ_EXPECTED_VOLUME_KEYS | wc -l | tr -d " ")"
')"
if [ "$out" = "kraft|kafka-kraft-cluster|8.2.5|docker-compose.kraft.yml|172.26.0.0/16|6" ]; then
    pass_test "KU02" "Explicit KAFKA_RUNTIME=kraft selects docker-compose.kraft.yml, 8.2.5, kafka-kraft-cluster, 6 vols"
else
    fail_test "KU02" "Explicit KRaft mode mismatch: ${out}"
fi

# ------------------------------------------------------------------------------
# KU03: Invalid KAFKA_RUNTIME rejected before mutation
# ------------------------------------------------------------------------------
ku03_ok=true
env -i PATH="$PATH" HOME="$HOME" KAFKA_RUNTIME="invalid-mode" bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_load_runtime_config' >/dev/null 2>&1 && ku03_ok=false
env -i PATH="$PATH" HOME="$HOME" KAFKA_RUNTIME="" bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_load_runtime_config' >/dev/null 2>&1 && ku03_ok=false
if [ "$ku03_ok" = "true" ]; then
    pass_test "KU03" "Invalid and empty KAFKA_RUNTIME rejected fail-closed before mutation"
else
    fail_test "KU03" "Invalid KAFKA_RUNTIME was accepted"
fi

# ------------------------------------------------------------------------------
# KU04: Conflicting or arbitrary KIQ_COMPOSE_FILE vs KAFKA_RUNTIME rejected
# ------------------------------------------------------------------------------
ku04_ok=true
env -i PATH="$PATH" HOME="$HOME" KAFKA_RUNTIME="zookeeper" KIQ_COMPOSE_FILE="${REPO_ROOT}/docker-compose.kraft.yml" \
    bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_load_runtime_config' >/dev/null 2>&1 && ku04_ok=false
env -i PATH="$PATH" HOME="$HOME" KAFKA_RUNTIME="kraft" KIQ_COMPOSE_FILE="${REPO_ROOT}/docker-compose.yml" \
    bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_load_runtime_config' >/dev/null 2>&1 && ku04_ok=false
env -i PATH="$PATH" HOME="$HOME" KAFKA_RUNTIME="kraft" KIQ_COMPOSE_FILE="/tmp/arbitrary.yml" \
    bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_load_runtime_config' >/dev/null 2>&1 && ku04_ok=false
if [ "$ku04_ok" = "true" ]; then
    pass_test "KU04" "Conflicting and arbitrary KIQ_COMPOSE_FILE overrides rejected for both modes"
else
    fail_test "KU04" "Conflicting KIQ_COMPOSE_FILE was accepted"
fi

# ------------------------------------------------------------------------------
# KU05: Mode-specific image version validation
# ------------------------------------------------------------------------------
ku05_ok=true
env -i PATH="$PATH" HOME="$HOME" KAFKA_RUNTIME="kraft" KRAFT_KAFKA_VERSION="7.5.0" \
    bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_load_runtime_config; kiq_validate_config' >/dev/null 2>&1 && ku05_ok=false
env -i PATH="$PATH" HOME="$HOME" KAFKA_RUNTIME="kraft" KRAFT_KAFKA_VERSION="latest" \
    bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_load_runtime_config; kiq_validate_config' >/dev/null 2>&1 && ku05_ok=false
env -i PATH="$PATH" HOME="$HOME" KAFKA_RUNTIME="zookeeper" KAFKA_VERSION="8.2.5" \
    bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_load_runtime_config; kiq_validate_config' >/dev/null 2>&1 && ku05_ok=false
if [ "$ku05_ok" = "true" ]; then
    pass_test "KU05" "Mode-specific version validation rejects 7.5.0/latest in KRaft and 8.2.5 in ZooKeeper"
else
    fail_test "KU05" "Mode-specific version validation failed"
fi

# ------------------------------------------------------------------------------
# KU06: Mode-specific service and volume inventories
# ------------------------------------------------------------------------------
inv_zk="$(env -i PATH="$PATH" HOME="$HOME" KAFKA_RUNTIME=zookeeper bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_load_runtime_config; echo "${KIQ_REQUIRED_SERVICES}|${KIQ_EXPECTED_VOLUME_KEYS}"')"
inv_kr="$(env -i PATH="$PATH" HOME="$HOME" KAFKA_RUNTIME=kraft bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_load_runtime_config; echo "${KIQ_REQUIRED_SERVICES}|${KIQ_EXPECTED_VOLUME_KEYS}"')"
if [[ "$inv_zk" == "zookeeper-1 zookeeper-2 zookeeper-3 kafka-1 kafka-2 kafka-3|zookeeper-1-data "* ]] && \
   [[ "$inv_kr" == "kafka-controller-1 kafka-controller-2 kafka-controller-3 kafka-1 kafka-2 kafka-3|kraft-controller-1-metadata "* ]]; then
    pass_test "KU06" "Mode-specific required service and persistent volume inventories match exact specifications"
else
    fail_test "KU06" "Inventories mismatch: zk=${inv_zk}, kr=${inv_kr}"
fi

# ------------------------------------------------------------------------------
# KU07 & KU08: Cross-mode project collision & cross-mode volume reuse rejected
# ------------------------------------------------------------------------------
XMODE_DIR="${TMP_BASE}/xmode"
make_mock_bin "$XMODE_DIR" "docker" '
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.30.0"; exit 0; fi
if [ "$1" = "info" ] && [[ "$*" == *"{{.ID}}"* ]]; then echo "daemon-xmode"; exit 0; fi
if [ "$1" = "ps" ]; then
    case "${MOCK_XM_SCENARIO:-}" in
        zk_container) echo "c1|'"${REPO_ROOT}"'|zookeeper-1||'"${REPO_ROOT}"'/docker-compose.yml" ;;
        kraft_container) echo "c2|'"${REPO_ROOT}"'|kafka-controller-1|kraft|'"${REPO_ROOT}"'/docker-compose.kraft.yml" ;;
    esac
    exit 0
fi
if [ "$1" = "volume" ] && [ "$2" = "ls" ]; then
    case "${MOCK_XM_SCENARIO:-}" in
        zk_volume) echo "shared-proj_zookeeper-1-data" ;;
        kraft_volume) echo "shared-proj_kraft-controller-1-metadata" ;;
    esac
    exit 0
fi
exit 0
'

ku07_ok=true
MOCK_XM_SCENARIO=zk_container KIQ_DOCKER_BIN="${XMODE_DIR}/docker" KIQ_STATE_DIR="${TMP_BASE}/st_xm" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="shared-proj" \
    bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_load_runtime_config; kiq_verify_project_identity' >/dev/null 2>&1 && ku07_ok=false
MOCK_XM_SCENARIO=kraft_container KIQ_DOCKER_BIN="${XMODE_DIR}/docker" KIQ_STATE_DIR="${TMP_BASE}/st_xm" \
    KAFKA_RUNTIME=zookeeper COMPOSE_PROJECT_NAME="shared-proj" \
    bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_load_runtime_config; kiq_verify_project_identity' >/dev/null 2>&1 && ku07_ok=false
# Also test persisted KRaft identity record blocking ZooKeeper mode even with 0 containers
mkdir -p "${TMP_BASE}/st_xm/identities/daemon-xmode"
echo '{"runtime_mode":"kraft"}' > "${TMP_BASE}/st_xm/identities/daemon-xmode/idrec-proj.json"
MOCK_XM_SCENARIO=none KIQ_DOCKER_BIN="${XMODE_DIR}/docker" KIQ_STATE_DIR="${TMP_BASE}/st_xm" \
    KAFKA_RUNTIME=zookeeper COMPOSE_PROJECT_NAME="idrec-proj" \
    bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_load_runtime_config; kiq_verify_project_identity' >/dev/null 2>&1 && ku07_ok=false

if [ "$ku07_ok" = "true" ]; then
    pass_test "KU07" "Cross-mode container and persisted-identity project collisions rejected in both directions"
else
    fail_test "KU07" "Cross-mode project collision was allowed"
fi

ku08_ok=true
MOCK_XM_SCENARIO=zk_volume KIQ_DOCKER_BIN="${XMODE_DIR}/docker" KIQ_STATE_DIR="${TMP_BASE}/st_xm" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="shared-proj" \
    bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_load_runtime_config; kiq_verify_project_identity' >/dev/null 2>&1 && ku08_ok=false
MOCK_XM_SCENARIO=kraft_volume KIQ_DOCKER_BIN="${XMODE_DIR}/docker" KIQ_STATE_DIR="${TMP_BASE}/st_xm" \
    KAFKA_RUNTIME=zookeeper COMPOSE_PROJECT_NAME="shared-proj" \
    bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_load_runtime_config; kiq_verify_project_identity' >/dev/null 2>&1 && ku08_ok=false
if [ "$ku08_ok" = "true" ]; then
    pass_test "KU08" "Cross-mode persistent volume collisions rejected even after containers are removed"
else
    fail_test "KU08" "Cross-mode volume collision was allowed"
fi

# ------------------------------------------------------------------------------
# KU09 - KU14: Persistent Cluster ID & Safe Storage Initialization State Machine
# ------------------------------------------------------------------------------
ST_DIR="${TMP_BASE}/storage"
ST_STATE="${TMP_BASE}/kiq_state"
make_mock_bin "$ST_DIR" "docker" '
if [ "$1" = "info" ] && [[ "$*" == *"{{.ID}}"* ]]; then echo "daemon-kraft-1"; exit 0; fi
if [ "$1" = "volume" ] && [ "$2" = "ls" ]; then
    if [ "${MOCK_ST_VOLS_EXIST:-false}" = "true" ]; then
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
make_mock_bin "$ST_DIR" "uuid-gen" '
echo "${MOCK_ST_UUID:-AbCdEfGhIjKlMnOpQrStUv}"
'
make_mock_bin "$ST_DIR" "inspect-vol" '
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
case "${MOCK_ST_INSPECT_MODE:-all_empty}" in
    all_empty) echo "EMPTY" ;;
    all_formatted) printf "FORMATTED|%s|%s|1\n" "${MOCK_ST_STORED_CID:-AbCdEfGhIjKlMnOpQrStUv}" "$nid" ;;
    wrong_cid) printf "FORMATTED|%s|%s|1\n" "ZzYyXxWwVvUuTtSsRrQqPp" "$nid" ;;
    wrong_nid)
        [ "$nid" -eq 101 ] && nid=102
        printf "FORMATTED|%s|%s|1\n" "${MOCK_ST_STORED_CID:-AbCdEfGhIjKlMnOpQrStUv}" "$nid" ;;
    missing_one)
        [ "$nid" -eq 3 ] && echo "EMPTY" || printf "FORMATTED|%s|%s|1\n" "${MOCK_ST_STORED_CID:-AbCdEfGhIjKlMnOpQrStUv}" "$nid" ;;
    non_empty_unfmt)
        [ "$nid" -eq 102 ] && echo "NON_EMPTY_UNFORMATTED" || printf "FORMATTED|%s|%s|1\n" "${MOCK_ST_STORED_CID:-AbCdEfGhIjKlMnOpQrStUv}" "$nid" ;;
    corrupt_meta)
        [ "$nid" -eq 1 ] && echo "CORRUPT_META" || printf "FORMATTED|%s|%s|1\n" "${MOCK_ST_STORED_CID:-AbCdEfGhIjKlMnOpQrStUv}" "$nid" ;;
esac
'

# KU09: First initialization generates one Cluster ID and confirms initialized=true
cid1="$(KIQ_DOCKER_BIN="${ST_DIR}/docker" KIQ_STATE_DIR="$ST_STATE" \
    KIQ_KRAFT_UUID_CMD="${ST_DIR}/uuid-gen" KIQ_KRAFT_STORAGE_INSPECT_CMD="${ST_DIR}/inspect-vol" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="st-proj-1" \
    bash -c '
        . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"
        . "'"${REPO_ROOT}"'/scripts/lib/kraft-storage.sh"
        kiq_load_runtime_config
        MOCK_ST_VOLS_EXIST=false MOCK_ST_INSPECT_MODE=all_empty kiq_kraft_prepare_identity_and_storage
        MOCK_ST_VOLS_EXIST=true MOCK_ST_INSPECT_MODE=all_formatted kiq_kraft_confirm_initialized
        printf "%s|%s\n" "$KRAFT_CLUSTER_ID" "$KIQ_KRAFT_FIRST_INIT"
    ')"
if [ "$cid1" = "AbCdEfGhIjKlMnOpQrStUv|false" ] && \
   [ -f "${ST_STATE}/identities/daemon-kraft-1/st-proj-1.json" ] && \
   grep -q '"initialized": true' "${ST_STATE}/identities/daemon-kraft-1/st-proj-1.json"; then
    pass_test "KU09" "First initialization generated one Cluster ID, verified 6 volumes, and persisted initialized=true"
else
    fail_test "KU09" "First initialization failed: ${cid1}"
fi

# KU10: Repeated initialization preserves exact Cluster ID without generating a new one
cid2="$(MOCK_ST_UUID="SHOULD_NOT_BE_USED_999" MOCK_ST_VOLS_EXIST=true MOCK_ST_INSPECT_MODE=all_formatted \
    KIQ_DOCKER_BIN="${ST_DIR}/docker" KIQ_STATE_DIR="$ST_STATE" \
    KIQ_KRAFT_UUID_CMD="${ST_DIR}/uuid-gen" KIQ_KRAFT_STORAGE_INSPECT_CMD="${ST_DIR}/inspect-vol" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="st-proj-1" \
    bash -c '
        . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"
        . "'"${REPO_ROOT}"'/scripts/lib/kraft-storage.sh"
        kiq_load_runtime_config
        kiq_kraft_prepare_identity_and_storage
        printf "%s|%s\n" "$KRAFT_CLUSTER_ID" "$KIQ_KRAFT_FIRST_INIT"
    ')"
if [ "$cid2" = "AbCdEfGhIjKlMnOpQrStUv|false" ]; then
    pass_test "KU10" "Repeated initialization reused exact persisted Cluster ID without reformatting"
else
    fail_test "KU10" "Repeated initialization did not preserve Cluster ID: ${cid2}"
fi

# KU11: Wrong stored Cluster ID rejected
if ! MOCK_ST_VOLS_EXIST=true MOCK_ST_INSPECT_MODE=wrong_cid \
    KIQ_DOCKER_BIN="${ST_DIR}/docker" KIQ_STATE_DIR="$ST_STATE" \
    KIQ_KRAFT_STORAGE_INSPECT_CMD="${ST_DIR}/inspect-vol" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="st-proj-1" \
    bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; . "'"${REPO_ROOT}"'/scripts/lib/kraft-storage.sh"; kiq_load_runtime_config; kiq_kraft_prepare_identity_and_storage' >/dev/null 2>&1; then
    pass_test "KU11" "Wrong stored Cluster ID rejected fail-closed before container start"
else
    fail_test "KU11" "Wrong stored Cluster ID was accepted"
fi

# KU12: Wrong stored Node ID rejected
if ! MOCK_ST_VOLS_EXIST=true MOCK_ST_INSPECT_MODE=wrong_nid \
    KIQ_DOCKER_BIN="${ST_DIR}/docker" KIQ_STATE_DIR="$ST_STATE" \
    KIQ_KRAFT_STORAGE_INSPECT_CMD="${ST_DIR}/inspect-vol" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="st-proj-1" \
    bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; . "'"${REPO_ROOT}"'/scripts/lib/kraft-storage.sh"; kiq_load_runtime_config; kiq_kraft_prepare_identity_and_storage' >/dev/null 2>&1; then
    pass_test "KU12" "Wrong stored node.id rejected fail-closed before container start"
else
    fail_test "KU12" "Wrong stored node.id was accepted"
fi

# KU13: Missing metadata in initialized storage, NON_EMPTY_UNFORMATTED, CORRUPT_META, and untracked formatted volumes fail closed
ku13_ok=true
for bad_mode in missing_one non_empty_unfmt corrupt_meta; do
    MOCK_ST_VOLS_EXIST=true MOCK_ST_INSPECT_MODE="$bad_mode" \
        KIQ_DOCKER_BIN="${ST_DIR}/docker" KIQ_STATE_DIR="$ST_STATE" \
        KIQ_KRAFT_STORAGE_INSPECT_CMD="${ST_DIR}/inspect-vol" \
        KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="st-proj-1" \
        bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; . "'"${REPO_ROOT}"'/scripts/lib/kraft-storage.sh"; kiq_load_runtime_config; kiq_kraft_prepare_identity_and_storage' >/dev/null 2>&1 && ku13_ok=false
done
# Untracked pre-formatted volume with NO identity record
MOCK_ST_VOLS_EXIST=true MOCK_ST_INSPECT_MODE=all_formatted \
    KIQ_DOCKER_BIN="${ST_DIR}/docker" KIQ_STATE_DIR="$ST_STATE" \
    KIQ_KRAFT_STORAGE_INSPECT_CMD="${ST_DIR}/inspect-vol" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="untracked-proj" \
    bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; . "'"${REPO_ROOT}"'/scripts/lib/kraft-storage.sh"; kiq_load_runtime_config; kiq_kraft_prepare_identity_and_storage' >/dev/null 2>&1 && ku13_ok=false
if [ "$ku13_ok" = "true" ]; then
    pass_test "KU13" "Missing metadata, non-empty unformatted, corrupt meta.properties, and untracked storage all fail closed"
else
    fail_test "KU13" "Ambiguous/damaged storage was allowed to proceed"
fi

# KU14: Concurrent initialization rejected via atomic O_CREAT|O_EXCL lockfile
mkdir -p "${ST_STATE}/identities/daemon-kraft-1"
printf '{"project":"locked-proj","pid":99999}\n' > "${ST_STATE}/identities/daemon-kraft-1/locked-proj.init.lock"
if ! MOCK_ST_VOLS_EXIST=false MOCK_ST_INSPECT_MODE=all_empty \
    KIQ_DOCKER_BIN="${ST_DIR}/docker" KIQ_STATE_DIR="$ST_STATE" \
    KIQ_KRAFT_UUID_CMD="${ST_DIR}/uuid-gen" KIQ_KRAFT_STORAGE_INSPECT_CMD="${ST_DIR}/inspect-vol" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="locked-proj" \
    bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; . "'"${REPO_ROOT}"'/scripts/lib/kraft-storage.sh"; kiq_load_runtime_config; kiq_kraft_prepare_identity_and_storage' >/dev/null 2>&1 && \
   [ -f "${ST_STATE}/identities/daemon-kraft-1/locked-proj.init.lock" ]; then
    pass_test "KU14" "Concurrent initialization rejected via atomic O_CREAT|O_EXCL lockfile without clobbering existing lock"
else
    fail_test "KU14" "Concurrent initialization lock guard failed"
fi

# ------------------------------------------------------------------------------
# KU15, KU16, KU22, KU23: KRaft Quorum & Broker Strict Health Qualification
# ------------------------------------------------------------------------------
KH_DIR="${TMP_BASE}/khealth"
make_mock_bin "$KH_DIR" "docker" '
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.30.0"; exit 0; fi
if [ "$1" = "info" ] && [[ "$*" == *"{{.ID}}"* ]]; then echo "daemon-kh"; exit 0; fi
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
            if [ "${MOCK_KH_MODE:-healthy}" = "one_ctrl_down" ]; then
                printf "kafka-controller-3|exited|Exited (0)|c3\n"
            else
                printf "kafka-controller-3|running|Up 10s (healthy)|c3\n"
            fi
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
            case "${MOCK_KH_MODE:-healthy}" in
                invalid_quorum)
                    echo "ERROR org.apache.kafka.common.errors.TimeoutException: Timed out waiting for quorum"
                    exit 0 ;;
                missing_leader)
                    printf "ClusterId: AbCdEfGhIjKlMnOpQrStUv\nLeaderId: -1\nLeaderEpoch: 0\nHighWatermark: -1\nMaxFollowerLag: 0\nMaxFollowerLagTimeMs: -1\nCurrentVoters: [101, 102, 103]\n"
                    exit 0 ;;
                voter_mismatch)
                    printf "ClusterId: AbCdEfGhIjKlMnOpQrStUv\nLeaderId: 101\nLeaderEpoch: 2\nHighWatermark: 10\nMaxFollowerLag: 0\nMaxFollowerLagTimeMs: 0\nCurrentVoters: [101, 102]\n"
                    exit 0 ;;
                *)
                    # Exercise Kafka 4.x KIP-853 JSON voter object format too!
                    printf "ClusterId: AbCdEfGhIjKlMnOpQrStUv\nLeaderId: 101\nLeaderEpoch: 3\nHighWatermark: 42\nMaxFollowerLag: 0\nMaxFollowerLagTimeMs: 50\nCurrentVoters: [{\"id\": 101, \"directoryId\": \"d1\"}, {\"id\": 102, \"directoryId\": \"d2\"}, {\"id\": 103, \"directoryId\": \"d3\"}]\n"
                    exit 0 ;;
            esac ;;
        *"kafka-metadata-quorum"*"describe --replication"*)
            if [ "${MOCK_KH_MODE:-healthy}" = "repl_cli_err" ]; then
                echo "Error while executing quorum command: Exception in thread main"
                exit 0
            fi
            printf "NodeId DirectoryId LogEndOffset Lag LastFetchTimestamp LastCaughtUpTimestamp Status\n"
            printf "101 d1 42 0 1731400000000 1731400000000 Leader\n"
            printf "102 d2 42 0 1731400000000 1731400000000 Follower\n"
            printf "103 d3 42 0 1731400000000 1731400000000 Follower\n"
            exit 0 ;;
        *"kafka-broker-api-versions"*)
            printf "kafka-1:19092 (id: 1 rack: rack-1) -> (ApiVersion)\n"
            printf "kafka-2:19093 (id: 2 rack: rack-2) -> (ApiVersion)\n"
            printf "kafka-3:19094 (id: 3 rack: rack-3) -> (ApiVersion)\n"
            exit 0 ;;
        *"kafka-cluster cluster-id"*)
            printf "Cluster ID: AbCdEfGhIjKlMnOpQrStUv\n"
            exit 0 ;;
        *"kafka-topics"*"--list"*)
            if [ "${MOCK_KH_MODE:-healthy}" = "topic_cli_err" ]; then
                echo "Error while executing topic command : Timed out waiting for a node assignment"
                exit 0
            fi
            exit 0 ;;
        *"--under-replicated-partitions"*|*"--unavailable-partitions"*|*"--under-min-isr-partitions"*|*"kafka-consumer-groups"*)
            exit 0 ;;
        *"df -Ph"*)
            printf "Filesystem Size Used Avail Use%% Mounted on\n/dev/vda1 100G 10G 90G 10%% /var/lib/kafka/data\n"
            exit 0 ;;
    esac
fi
exit 0
'

# KU15: Malformed / error-injected quorum output rejected with UNKNOWN (exit 2)
rc=0
out="$(MOCK_KH_MODE=invalid_quorum KIQ_DOCKER_BIN="${KH_DIR}/docker" KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="kh-proj" \
    "${REPO_ROOT}/scripts/health-check.sh" --json 2>/dev/null)" || rc=$?
if [ "$rc" -eq 2 ] && printf "%s" "$out" | grep -q '"state": "UNKNOWN"'; then
    pass_test "KU15" "Invalid/error-injected kafka-metadata-quorum output rejected as UNKNOWN (exit 2)"
else
    fail_test "KU15" "Invalid quorum output handling failed (rc=${rc})"
fi

# KU16: Missing leader, voter mismatch, and 1 stopped controller cannot report HEALTHY
rc_ml=0; rc_vm=0; rc_cd=0
MOCK_KH_MODE=missing_leader KIQ_DOCKER_BIN="${KH_DIR}/docker" KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="kh-proj" \
    "${REPO_ROOT}/scripts/health-check.sh" --json >/dev/null 2>&1 || rc_ml=$?
MOCK_KH_MODE=voter_mismatch KIQ_DOCKER_BIN="${KH_DIR}/docker" KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="kh-proj" \
    "${REPO_ROOT}/scripts/health-check.sh" --json >/dev/null 2>&1 || rc_vm=$?
out_cd="$(MOCK_KH_MODE=one_ctrl_down KIQ_DOCKER_BIN="${KH_DIR}/docker" KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="kh-proj" \
    "${REPO_ROOT}/scripts/health-check.sh" --json 2>/dev/null)" || rc_cd=$?
if [ "$rc_ml" -eq 1 ] && [ "$rc_vm" -eq 1 ] && [ "$rc_cd" -eq 1 ] && \
   printf "%s" "$out_cd" | grep -q '"state": "DEGRADED"'; then
    pass_test "KU16" "Missing leader (UNHEALTHY/1), voter mismatch (DEGRADED/1), and 1 stopped controller (DEGRADED/1) never report HEALTHY"
else
    fail_test "KU16" "Quorum degradation checks failed (ml=${rc_ml}, vm=${rc_vm}, cd=${rc_cd})"
fi

# KU22: Healthy KRaft JSON schema and exit code 0 contract
rc=0
out="$(MOCK_KH_MODE=healthy KIQ_DOCKER_BIN="${KH_DIR}/docker" KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="kh-proj" \
    "${REPO_ROOT}/scripts/health-check.sh" --json 2>/dev/null)" || rc=$?
if [ "$rc" -eq 0 ] && python3 -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["runtime_mode"] == "kraft"
assert d["state"] == "HEALTHY"
assert d["exit_code"] == 0
assert d["cluster_id"] == "AbCdEfGhIjKlMnOpQrStUv"
assert d["registered_broker_ids"] == [1, 2, 3]
assert "zookeeper_ensemble" not in d
cq = d["controller_quorum"]
assert cq["expected_voter_ids"] == [101, 102, 103]
assert cq["current_voter_ids"] == [101, 102, 103]
assert cq["leader_id"] == 101
assert cq["leader_epoch"] == 3
assert cq["high_watermark"] == 42
assert len(cq["replication"]) == 3
' "$out"; then
    pass_test "KU22" "KRaft health-check.sh --json preserves exit contract and emits structured controller_quorum schema"
else
    fail_test "KU22" "KRaft healthy JSON schema check failed (rc=${rc})"
fi

# KU23: CLI error record inside rc=0 output (replication & topic list) fails closed (exit 2)
rc1=0; rc2=0
MOCK_KH_MODE=repl_cli_err KIQ_DOCKER_BIN="${KH_DIR}/docker" KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="kh-proj" \
    "${REPO_ROOT}/scripts/health-check.sh" --json >/dev/null 2>&1 || rc1=$?
MOCK_KH_MODE=topic_cli_err KIQ_DOCKER_BIN="${KH_DIR}/docker" KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="kh-proj" \
    "${REPO_ROOT}/scripts/health-check.sh" --json >/dev/null 2>&1 || rc2=$?
if [ "$rc1" -eq 2 ] && [ "$rc2" -eq 2 ]; then
    pass_test "KU23" "Kafka CLI error records in rc=0 quorum replication and topic outputs rejected as UNKNOWN (exit 2)"
else
    fail_test "KU23" "CLI error parsing failed (rc1=${rc1}, rc2=${rc2})"
fi

# ------------------------------------------------------------------------------
# KU17 & KU18: Controller startup timeout & Broker startup timeout return nonzero
# ------------------------------------------------------------------------------
KS_DIR="${TMP_BASE}/kstart"
KS_LOG="${KS_DIR}/docker.log"
make_mock_bin "$KS_DIR" "docker" '
printf "%s\n" "$*" >> "'"${KS_LOG}"'"
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.30.0"; exit 0; fi
if [ "$1" = "context" ] && [ "$2" = "show" ]; then echo "default"; exit 0; fi
if [ "$1" = "context" ] && [ "$2" = "inspect" ]; then echo "unix:///var/run/docker.sock"; exit 0; fi
if [ "$1" = "info" ]; then
    [[ "$*" == *"{{.ID}}"* ]] && { echo "daemon-ks"; exit 0; }
    echo "linux|x86_64|8|17179869184|/var/lib/docker|overlay2|Docker Desktop"
    exit 0
fi
if [ "$1" = "image" ] && [ "$2" = "inspect" ]; then exit 0; fi
if [ "$1" = "run" ] && [[ "$*" == *"--entrypoint df"* ]]; then
    printf "Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/vda1 104857600 10485760 94371840 10%% /var/lib/kafka/data\n"
    exit 0
fi
if [ "$1" = "ps" ] || [ "$1" = "network" ] || [ "$1" = "volume" ]; then exit 0; fi
if [ "$1" = "compose" ]; then
    case "$*" in
        *"config --quiet"*|*" up -d "*) exit 0 ;;
        *"kafka-metadata-quorum"*"describe --status"*)
            if [ "${MOCK_KS_MODE:-ctrl_timeout}" = "ctrl_timeout" ]; then
                echo "LeaderId: -1"
                exit 1
            fi
            printf "ClusterId: AbCdEfGhIjKlMnOpQrStUv\nLeaderId: 101\nCurrentVoters: [101, 102, 103]\n"
            exit 0 ;;
        *"kafka-broker-api-versions"*)
            exit 1 ;;
    esac
fi
exit 0
'

# KU17: Controller timeout aborts before starting brokers and never prints ready banner
: > "$KS_LOG"
rc=0
out="$(MOCK_KS_MODE=ctrl_timeout KIQ_DOCKER_BIN="${KS_DIR}/docker" KIQ_STATE_DIR="${TMP_BASE}/ks_st1" \
    KIQ_KRAFT_UUID_CMD="${ST_DIR}/uuid-gen" KIQ_KRAFT_STORAGE_INSPECT_CMD="${ST_DIR}/inspect-vol" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="ks-proj-1" \
    PREFLIGHT_SKIP_HOST_PORT_BIND_TEST=true \
    KRAFT_CONTROLLER_STARTUP_TIMEOUT_SECONDS=2 READINESS_POLL_INTERVAL_SECONDS=1 \
    "${REPO_ROOT}/scripts/start-cluster.sh" 2>&1)" || rc=$?
if [ "$rc" -eq 124 ] && ! printf "%s" "$out" | grep -q "KRaft Cluster Ready" && \
   ! grep -q "up -d kafka-1" "$KS_LOG"; then
    pass_test "KU17" "Controller quorum startup timeout returned 124 without starting brokers or printing ready banner"
else
    fail_test "KU17" "Controller startup timeout behavior failed (rc=${rc})"
fi

# KU18: Broker startup timeout returns 124 without printing ready banner
: > "$KS_LOG"
rc=0
out="$(MOCK_KS_MODE=broker_timeout KIQ_DOCKER_BIN="${KS_DIR}/docker" KIQ_STATE_DIR="${TMP_BASE}/ks_st2" \
    KIQ_KRAFT_UUID_CMD="${ST_DIR}/uuid-gen" KIQ_KRAFT_STORAGE_INSPECT_CMD="${ST_DIR}/inspect-vol" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="ks-proj-2" \
    PREFLIGHT_SKIP_HOST_PORT_BIND_TEST=true \
    KRAFT_CONTROLLER_STARTUP_TIMEOUT_SECONDS=5 KAFKA_STARTUP_TIMEOUT_SECONDS=2 READINESS_POLL_INTERVAL_SECONDS=1 \
    "${REPO_ROOT}/scripts/start-cluster.sh" 2>&1)" || rc=$?
if [ "$rc" -eq 124 ] && ! printf "%s" "$out" | grep -q "KRaft Cluster Ready" && \
   grep -q "up -d kafka-1" "$KS_LOG"; then
    pass_test "KU18" "Broker registration startup timeout returned 124 without printing ready banner"
else
    fail_test "KU18" "Broker startup timeout behavior failed (rc=${rc})"
fi

# ------------------------------------------------------------------------------
# KU19 & KU20: KRaft Preflight Excludes ZK & Includes Controller JVMs in Budget
# ------------------------------------------------------------------------------
KP_DIR="${TMP_BASE}/kpre"
KP_LOG="${KP_DIR}/docker.log"
make_mock_bin "$KP_DIR" "docker" '
printf "%s\n" "$*" >> "'"${KP_LOG}"'"
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.30.0"; exit 0; fi
if [ "$1" = "context" ] && [ "$2" = "show" ]; then echo "default"; exit 0; fi
if [ "$1" = "context" ] && [ "$2" = "inspect" ]; then echo "unix:///var/run/docker.sock"; exit 0; fi
if [ "$1" = "info" ]; then
    [[ "$*" == *"{{.ID}}"* ]] && { echo "daemon-kp"; exit 0; }
    echo "linux|x86_64|8|${MOCK_KP_RAM_BYTES:-17179869184}|/var/lib/docker|overlay2|Docker Desktop"
    exit 0
fi
if [ "$1" = "image" ] && [ "$2" = "inspect" ]; then
    # Fail explicitly if preflight ever asks for ZooKeeper in KRaft mode!
    if [[ "$2" == *"zookeeper"* ]] || [[ "$*" == *"cp-zookeeper"* ]]; then exit 1; fi
    exit 0
fi
if [ "$1" = "run" ] && [[ "$*" == *"--entrypoint df"* ]]; then
    printf "Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/vda1 104857600 10485760 94371840 10%% /var/lib/kafka/data\n"
    exit 0
fi
if [ "$1" = "compose" ] && [[ "$*" == *"config --quiet"* ]]; then exit 0; fi
if [ "$1" = "ps" ] || [ "$1" = "network" ] || [ "$1" = "volume" ]; then exit 0; fi
exit 0
'

# KU19: KRaft preflight excludes ZooKeeper images and ZooKeeper/controller host ports (8 ports, 3 images)
: > "$KP_LOG"
rc=0
out="$(KIQ_DOCKER_BIN="${KP_DIR}/docker" KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="kp-proj" \
    PREFLIGHT_SKIP_HOST_PORT_BIND_TEST=true \
    "${REPO_ROOT}/scripts/preflight.sh" --json 2>/dev/null)" || rc=$?
if [ "$rc" -eq 0 ] && ! grep -q "cp-zookeeper" "$KP_LOG" && python3 -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["runtime_mode"] == "kraft"
assert d["kafka_version"] == "8.2.5"
by_id = {c["id"]: c["detail"] for c in d["checks"]}
assert "All 3 pinned required images (kraft mode)" in by_id["required_images"]
assert "All 8 configured host ports (kraft mode)" in by_id["host_ports"]
assert "3x KRaft controllers" in by_id["memory_budget"]
' "$out"; then
    pass_test "KU19" "KRaft preflight excludes ZooKeeper images/ports and checks exact 3 images + 8 host ports"
else
    fail_test "KU19" "KRaft preflight dependency isolation failed (rc=${rc})"
fi

# KU20: KRaft memory budget accounts for 3 controller JVMs + 3 broker JVMs
# With 3x1G broker heap + 3x1G controller heap = 6144 MiB on a 5120 MiB daemon -> FATAL!
# (Without controller JVMs, 3x1G = 3072 MiB would have falsely passed!)
rc=0
out="$(MOCK_KP_RAM_BYTES=$((5120 * 1048576)) KIQ_DOCKER_BIN="${KP_DIR}/docker" KAFKA_RUNTIME=kraft \
    KRAFT_CONTROLLER_HEAP_SIZE=1G KRAFT_CONTROLLER_MEMORY_LIMIT=2G KAFKA_HEAP_SIZE=1G KAFKA_MEMORY_LIMIT=2G \
    COMPOSE_PROJECT_NAME="kp-proj" PREFLIGHT_SKIP_HOST_PORT_BIND_TEST=true \
    "${REPO_ROOT}/scripts/preflight.sh" --json 2>/dev/null)" || rc=$?
if [ "$rc" -eq 1 ] && python3 -c '
import json, sys
d = json.loads(sys.argv[1])
by_id = {c["id"]: c for c in d["checks"]}
assert by_id["memory_budget"]["status"] == "FATAL"
assert "6144 MiB" in by_id["memory_budget"]["detail"]
' "$out"; then
    pass_test "KU20" "KRaft preflight memory_budget includes 3 controller JVMs + 3 broker JVMs (6144 MiB FATAL on 5120 MiB daemon)"
else
    fail_test "KU20" "KRaft controller JVM memory budget check failed (rc=${rc})"
fi

# ------------------------------------------------------------------------------
# KU21: Purge rejects foreign-mode volumes and cleans up valid KRaft volumes + identity record
# ------------------------------------------------------------------------------
KPG_DIR="${TMP_BASE}/kpurge"
KPG_LOG="${KPG_DIR}/docker.log"
KPG_STATE="${TMP_BASE}/kpg_state"
make_mock_bin "$KPG_DIR" "docker" '
printf "%s\n" "$*" >> "'"${KPG_LOG}"'"
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.30.0"; exit 0; fi
if [ "$1" = "info" ] && [[ "$*" == *"{{.ID}}"* ]]; then echo "daemon-kpg"; exit 0; fi
if [ "$1" = "ps" ]; then
    for a in "$@"; do if [[ "$a" == volume=* ]]; then exit 0; fi; done
    if [ "${MOCK_KPG_MODE:-foreign}" = "valid_kraft" ]; then
        echo "c1|'"${REPO_ROOT}"'|kafka-controller-1|kraft|'"${REPO_ROOT}"'/docker-compose.kraft.yml"
    fi
    exit 0
fi
if [ "$1" = "network" ] && [ "$2" = "ls" ]; then exit 0; fi
if [ "$1" = "compose" ] && [[ "$*" == *"config --format json"* ]]; then
    echo "{\"volumes\":{\"kraft-controller-1-metadata\":{},\"kraft-controller-2-metadata\":{},\"kraft-controller-3-metadata\":{},\"kraft-broker-1-data\":{},\"kraft-broker-2-data\":{},\"kraft-broker-3-data\":{}}}"
    exit 0
fi
if [ "$1" = "volume" ] && [ "$2" = "ls" ]; then
    if [ "${MOCK_KPG_MODE:-foreign}" = "foreign" ]; then
        echo "kpg-proj_zookeeper-1-data"
    else
        echo "kpg-proj_kraft-controller-1-metadata"
        echo "kpg-proj_kraft-broker-1-data"
    fi
    exit 0
fi
if [ "$1" = "volume" ] && [ "$2" = "inspect" ]; then
    vol="${@: -1}"
    vk="${vol#kpg-proj_}"
    fmt="$4"
    [[ "$fmt" == *"|"* ]] && echo "kpg-proj|${vk}|'"${REPO_ROOT}"'|kraft" || echo "'"${REPO_ROOT}"'"
    exit 0
fi
exit 0
'

# Reject foreign ZooKeeper volume during KRaft purge
: > "$KPG_LOG"
ku21_ok=true
MOCK_KPG_MODE=foreign KIQ_DOCKER_BIN="${KPG_DIR}/docker" KIQ_STATE_DIR="$KPG_STATE" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="kpg-proj" \
    "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "kpg-proj" >/dev/null 2>&1 && ku21_ok=false
grep -q "volume rm" "$KPG_LOG" && ku21_ok=false

# Valid KRaft purge removes owned volumes AND persisted identity record
mkdir -p "${KPG_STATE}/identities/daemon-kpg"
printf '{"runtime_mode":"kraft","docker_daemon_id":"daemon-kpg","project":"kpg-proj","repo_root":"%s"}\n' "$REPO_ROOT" > "${KPG_STATE}/identities/daemon-kpg/kpg-proj.json"
: > "$KPG_LOG"
MOCK_KPG_MODE=valid_kraft KIQ_DOCKER_BIN="${KPG_DIR}/docker" KIQ_STATE_DIR="$KPG_STATE" \
    KAFKA_RUNTIME=kraft COMPOSE_PROJECT_NAME="kpg-proj" \
    "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "kpg-proj" >/dev/null 2>&1 || ku21_ok=false
[ -f "${KPG_STATE}/identities/daemon-kpg/kpg-proj.json" ] && ku21_ok=false
grep -q "volume rm kpg-proj_kraft-controller-1-metadata" "$KPG_LOG" || ku21_ok=false

if [ "$ku21_ok" = "true" ]; then
    pass_test "KU21" "KRaft purge rejects foreign-mode volumes (zero mutations) and removes only verified KRaft volumes + identity record"
else
    fail_test "KU21" "KRaft purge mode isolation check failed"
fi

# ------------------------------------------------------------------------------
# KU24: External readiness in KRaft mode still requires verified Cluster ID
# ------------------------------------------------------------------------------
KR_DIR="${TMP_BASE}/kprobe"
make_mock_bin "$KR_DIR" "probe-mock" '
tool="$1"; shift
case "$tool:$*" in
    kafka-broker-api-versions:*)
        printf "b1:9092 (id: 1 rack: r1) -> (ApiVersion)\nb2:9093 (id: 2 rack: r2) -> (ApiVersion)\nb3:9094 (id: 3 rack: r3) -> (ApiVersion)\n"
        exit 0 ;;
    kafka-cluster:*cluster-id*)
        printf "Cluster ID: actual-kraft-cid\n"
        exit 0 ;;
esac
exit 0
'

rc_missing=0; rc_wrong=0
KAFKA_RUNTIME=kraft KIQ_PROBE_CMD_RUNNER="${KR_DIR}/probe-mock" \
    "${REPO_ROOT}/scripts/readiness-probe.sh" --mode external --bootstrap-servers "b1:9092" --json >/dev/null 2>&1 || rc_missing=$?
out_wrong="$(KAFKA_RUNTIME=kraft KIQ_PROBE_CMD_RUNNER="${KR_DIR}/probe-mock" \
    "${REPO_ROOT}/scripts/readiness-probe.sh" --mode external --expected-cluster-id "wrong-kraft-cid" --bootstrap-servers "b1:9092" --json 2>/dev/null)" || rc_wrong=$?
if [ "$rc_missing" -eq 2 ] && [ "$rc_wrong" -eq 1 ] && \
   printf "%s" "$out_wrong" | grep -q '"failed_stage": "cluster_id"'; then
    pass_test "KU24" "KRaft external readiness requires --expected-cluster-id (exit 2) and rejects mismatch before mutation (exit 1)"
else
    fail_test "KU24" "KRaft external readiness identity guard failed (missing=${rc_missing}, wrong=${rc_wrong})"
fi

printf "\nKIQ-PR02 KRaft Unit Summary: passed=%d failed=%d\n" "$PASS_COUNT" "$FAIL_COUNT"
if [ "$FAIL_COUNT" -gt 0 ]; then
    exit 1
fi
exit 0
