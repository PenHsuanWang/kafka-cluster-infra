#!/usr/bin/env bash
# ==============================================================================
# KIQ-PR03-FIX02 Cross-Component Review Remediation Regression Suite (R10-R15)
#
# Uses REAL repository implementations on BOTH sides of every contract boundary
# (only external Docker/Kafka CLI calls are mocked at the process boundary):
#   - R10 (2 cases): Shared kiq_write_run_manifest -> kiq_verify_run_manifest ->
#                    real stop-cluster.sh guarded purge end-to-end
#   - R11 (6 cases): Pre-existing manifest preservation, exclusive-create race,
#                    1-of-2 isolation manifest collision, partial startup purge,
#                    cleanup failure manifest preservation, removal failure prop.
#   - R12 (8 cases): Crash-safe REVOCATION_PENDING / REVOKED / REENROLLMENT_PENDING
#                    state machine, shared lifecycle lock, nested startup lock
#                    re-entry, foreign/malformed principal-state fail-closed
#   - R13 (5 cases): Empty/malformed Cluster ID on initialized manifest, external
#                    & auxiliary port drift rejection, authorized port update
#   - R14 (6 cases): Removed application cleanup, renamed principal cleanup,
#                    narrowed namespace reconciliation, malformed ACL output
#                    rejection, silent no-op post-apply verify failure, idempotency
#   - R15 (5 cases): Unexpected extra CA in PKCS12 truststore rejection, clean
#                    anchor verify + principal-state preservation across replace,
#                    missing/unreadable/blocked/authorized container secret checks
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
TMP_BASE="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/kiq-pr03-fix02.XXXXXX")" && pwd -P)"
trap 'chmod -R u+rwx "$TMP_BASE" 2>/dev/null || true; rm -rf "$TMP_BASE"' EXIT

PASS_COUNT=0
FAIL_COUNT=0

pass_test() {
    PASS_COUNT=$((PASS_COUNT + 1))
    printf "[PASS] %s — %s\n" "$1" "$2"
}

fail_test() {
    FAIL_COUNT=$((FAIL_COUNT + 1))
    printf "[FAIL] %s — %s\n" "$1" "$2" >&2
}

make_mock_bin() {
    local dir="$1" name="$2" body="$3"
    mkdir -p "$dir"
    cat > "${dir}/${name}" <<EOF
#!/usr/bin/env bash
set -euo pipefail
${body}
EOF
    chmod +x "${dir}/${name}"
}

printf "=== KIQ-PR03-FIX02 Cross-Component Remediation Regression Tests (R10-R15) ===\n"

# ==============================================================================
# R10 & R11 — Real Shared Run Manifest -> Real Verifier -> Real stop-cluster.sh
# ==============================================================================
R10_DIR="${TMP_BASE}/r10"
R10_STATE="${TMP_BASE}/r10_state"
R10_LOG="${R10_DIR}/docker.log"
mkdir -p "$R10_DIR" "$R10_STATE"

# Shadow repository containing REAL runtime.sh, kraft-storage.sh, environment.sh,
# security.sh, stop-cluster.sh, and BOTH real PR03 runners (only preflight/start
# are controlled test drivers so real stop-cluster.sh purge & kiq_verify_run_manifest execute!)
R10_REPO="${TMP_BASE}/r10_repo"
mkdir -p "${R10_REPO}/scripts/lib" "${R10_REPO}/tests/integration"
cp "${REPO_ROOT}/.env" "${REPO_ROOT}/docker-compose.yml" "${REPO_ROOT}/docker-compose.kraft.yml" "${REPO_ROOT}/docker-compose.kraft.security.yml" "${R10_REPO}/"
cp -R "${REPO_ROOT}/config" "${R10_REPO}/config"
cp "${REPO_ROOT}/scripts/lib/"*.sh "${R10_REPO}/scripts/lib/"
cp "${REPO_ROOT}/scripts/stop-cluster.sh" "${R10_REPO}/scripts/stop-cluster.sh"
cp "${REPO_ROOT}/tests/integration/run_pr03_security_tests.sh" "${R10_REPO}/tests/integration/"
cp "${REPO_ROOT}/tests/integration/run_pr03_isolation_tests.sh" "${R10_REPO}/tests/integration/"
cat > "${R10_REPO}/scripts/preflight.sh" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat > "${R10_REPO}/scripts/start-cluster.sh" <<'EOF'
#!/usr/bin/env bash
# Simulate partial startup creating an owned volume/container BEFORE failing
if [ -n "${MOCK_CREATE_VOL_MARKER:-}" ]; then
    printf "%s_kraft-broker-1-data\n" "${COMPOSE_PROJECT_NAME}" > "$MOCK_CREATE_VOL_MARKER"
fi
exit 1
EOF
chmod +x "${R10_REPO}/scripts/"*.sh "${R10_REPO}/tests/integration/"*.sh

make_mock_bin "$R10_DIR" "docker" '
printf "%s\n" "$*" >> "'"${R10_LOG}"'"
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.30.0"; exit 0; fi
if [ "$1" = "info" ] && [[ "$*" == *"{{.ID}}"* ]]; then echo "daemon-r10"; exit 0; fi
if [ "$1" = "info" ] && [[ "$*" == *"{{.MemTotal}}"* ]]; then echo "34359738368"; exit 0; fi
if [ "$1" = "info" ]; then exit 0; fi
if [ "$1" = "ps" ]; then
    for a in "$@"; do if [[ "$a" == volume=* ]]; then exit 0; fi; done
    if [ -n "${MOCK_CREATE_VOL_MARKER:-}" ] && [ -f "${MOCK_CREATE_VOL_MARKER}" ] && [[ "$*" == *"|"* ]]; then
        echo "c1|'"${R10_REPO}"'|kafka-1|kraft|'"${R10_REPO}"'/docker-compose.kraft.yml"
    fi
    exit 0
fi
if [ "$1" = "network" ] && [ "$2" = "ls" ]; then exit 0; fi
if [ "$1" = "compose" ] && [[ "$*" == *"config --format json"* ]]; then
    echo "{\"volumes\":{\"kraft-controller-1-metadata\":{},\"kraft-controller-2-metadata\":{},\"kraft-controller-3-metadata\":{},\"kraft-broker-1-data\":{},\"kraft-broker-2-data\":{},\"kraft-broker-3-data\":{}}}"
    exit 0
fi
if [ "$1" = "volume" ] && [ "$2" = "ls" ]; then
    if [ -n "${MOCK_CREATE_VOL_MARKER:-}" ] && [ -f "${MOCK_CREATE_VOL_MARKER}" ]; then
        cat "${MOCK_CREATE_VOL_MARKER}"
    fi
    exit 0
fi
if [ "$1" = "volume" ] && [ "$2" = "inspect" ]; then
    vol="${@: -1}"
    proj="${vol%_kraft-broker-1-data}"
    if [[ "$*" == *"|"* ]]; then
        echo "${proj}|kraft-broker-1-data|'"${R10_REPO}"'|kraft"
    else
        echo "'"${R10_REPO}"'"
    fi
    exit 0
fi
if [ "$1" = "volume" ] && [ "$2" = "rm" ]; then
    if [ "${MOCK_VOL_RM_FAIL:-false}" = "true" ]; then
        echo "simulated volume rm failure" >&2
        exit 1
    fi
    exit 0
fi
exit 0
'

# R10.1: Shared kiq_write_run_manifest -> real kiq_verify_run_manifest (and reject missing owned_by_current_run)
R10_MF="${R10_STATE}/runs/kiq-pr03-sec-r10direct.run-manifest.json"
r10_1_ok=true
env -i PATH="$PATH" HOME="$HOME" KIQ_DOCKER_BIN="${R10_DIR}/docker" KIQ_STATE_DIR="$R10_STATE" \
    KAFKA_RUNTIME=kraft ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME=kiq-pr03-sec-r10direct bash -c '
    . "'"${R10_REPO}"'/scripts/lib/runtime.sh"
    kiq_load_runtime_config && kiq_validate_config
    kiq_write_run_manifest "'"${R10_MF}"'" "r10direct" "kiq-pr03-sec-r10direct" "daemon-r10" "kraft"
    kiq_verify_run_manifest "'"${R10_MF}"'" "r10direct"
' >/dev/null 2>&1 || r10_1_ok=false
python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
assert d["owned_by_current_run"] is True
assert d["runtime_mode"] == "kraft"
assert d["docker_daemon_id"] == "daemon-r10"
assert d["run_id"] == "r10direct"
' "$R10_MF" || r10_1_ok=false
# Verify omitting owned_by_current_run fails real verifier
R10_BAD_MF="${R10_STATE}/runs/bad.run-manifest.json"
printf '{"schema_version":1,"run_id":"r10direct","project":"kiq-pr03-sec-r10direct","repo_root":"%s","docker_daemon_id":"daemon-r10","runtime_mode":"kraft"}\n' "$R10_REPO" > "$R10_BAD_MF"
env -i PATH="$PATH" HOME="$HOME" KIQ_DOCKER_BIN="${R10_DIR}/docker" KIQ_STATE_DIR="$R10_STATE" \
    KAFKA_RUNTIME=kraft ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME=kiq-pr03-sec-r10direct bash -c '
    . "'"${R10_REPO}"'/scripts/lib/runtime.sh"
    kiq_load_runtime_config && kiq_validate_config
    kiq_verify_run_manifest "'"${R10_BAD_MF}"'" "r10direct"
' >/dev/null 2>&1 && r10_1_ok=false
rm -f "$R10_MF" "$R10_BAD_MF"
if [ "$r10_1_ok" = "true" ]; then
    pass_test "PR3F2_R10_1" "Shared kiq_write_run_manifest emits owned_by_current_run=true and passes real kiq_verify_run_manifest"
else
    fail_test "PR3F2_R10_1" "Shared run manifest writer/verifier contract failed"
fi

# R10.2: Cross-component REAL run_pr03_security_tests.sh -> REAL stop-cluster.sh purge -> REAL kiq_verify_run_manifest
: > "$R10_LOG"
rm -f "${R10_DIR}/vol_r10_2"
r10_2_rc=0; r10_2_out=""
r10_2_out="$(MOCK_CREATE_VOL_MARKER="${R10_DIR}/vol_r10_2" IT_RUN_ID="r10realpurge" KIQ_DOCKER_BIN="${R10_DIR}/docker" KIQ_STATE_DIR="$R10_STATE" \
    "${R10_REPO}/tests/integration/run_pr03_security_tests.sh" 2>&1)" || r10_2_rc=$?
# Note: start-cluster.sh exited 1 (ES01 FAIL), then REAL stop-cluster.sh verified manifest & removed volume & runner exited 1 with CLEANUP_FAILED=false!
if [ "$r10_2_rc" -eq 1 ] && \
   printf "%s" "$r10_2_out" | grep -q "CLEANUP_FAILED=false" && \
   grep -q "volume rm kiq-pr03-sec-r10realpurge_kraft-broker-1-data" "$R10_LOG" && \
   [ ! -e "${R10_STATE}/runs/kiq-pr03-sec-r10realpurge.run-manifest.json" ]; then
    pass_test "PR3F2_R10_2" "Cross-component PR03 runner -> real stop-cluster.sh guarded purge accepted run manifest and deleted owned volume"
else
    fail_test "PR3F2_R10_2" "Real stop-cluster.sh purge rejected PR03 manifest or failed cleanup (rc=${r10_2_rc})"
fi

# R11.1: Pre-existing run manifest collision preserves exact pre-existing file contents (NOT deleted by finalizer!)
mkdir -p -m 0700 "${R10_STATE}/runs"
PRE_MF="${R10_STATE}/runs/kiq-pr03-sec-r11pre1.run-manifest.json"
PRE_CONTENT='{"schema_version":1,"owned_by_current_run":true,"run_id":"other-active-run","sentinel":"DO_NOT_DELETE"}'
printf "%s\n" "$PRE_CONTENT" > "$PRE_MF"
r11_1_rc=0
IT_RUN_ID="r11pre1" KIQ_DOCKER_BIN="${R10_DIR}/docker" KIQ_STATE_DIR="$R10_STATE" \
    "${R10_REPO}/tests/integration/run_pr03_security_tests.sh" >/dev/null 2>&1 || r11_1_rc=$?
if [ "$r11_1_rc" -eq 2 ] && [ -f "$PRE_MF" ] && [ "$(cat "$PRE_MF")" = "$PRE_CONTENT" ]; then
    pass_test "PR3F2_R11_1" "Pre-existing run manifest collision exits 2 and preserves exact pre-existing manifest contents"
else
    fail_test "PR3F2_R11_1" "Pre-existing run manifest was deleted or altered on collision (rc=${r11_1_rc})"
fi
rm -f "$PRE_MF"

# R11.2: Exclusive manifest creation failure (read-only runs dir) preserves existing evidence and exits 2
chmod 500 "${R10_STATE}/runs"
r11_2_rc=0
IT_RUN_ID="r11rodir" KIQ_DOCKER_BIN="${R10_DIR}/docker" KIQ_STATE_DIR="$R10_STATE" \
    "${R10_REPO}/tests/integration/run_pr03_security_tests.sh" >/dev/null 2>&1 || r11_2_rc=$?
chmod 700 "${R10_STATE}/runs"
if [ "$r11_2_rc" -eq 2 ] && [ ! -e "${R10_STATE}/runs/kiq-pr03-sec-r11rodir.run-manifest.json" ]; then
    pass_test "PR3F2_R11_2" "Exclusive run manifest creation failure aborts fail-closed (exit=2) without mutating resources"
else
    fail_test "PR3F2_R11_2" "Exclusive manifest creation failure did not fail closed cleanly (rc=${r11_2_rc})"
fi

# R11.3: Isolation runner where 1 of 2 manifests (LAB) already exists -> exits 2, preserves LAB manifest, leaves zero INT manifest
LAB_PRE="${R10_STATE}/runs/kiq-pr03-lab-r11iso1.run-manifest.json"
printf "%s\n" "$PRE_CONTENT" > "$LAB_PRE"
r11_3_rc=0
IT_RUN_ID="r11iso1" KIQ_DOCKER_BIN="${R10_DIR}/docker" KIQ_STATE_DIR="$R10_STATE" \
    "${R10_REPO}/tests/integration/run_pr03_isolation_tests.sh" >/dev/null 2>&1 || r11_3_rc=$?
if [ "$r11_3_rc" -eq 2 ] && [ -f "$LAB_PRE" ] && [ "$(cat "$LAB_PRE")" = "$PRE_CONTENT" ] && \
   [ ! -e "${R10_STATE}/runs/kiq-pr03-int-r11iso1.run-manifest.json" ]; then
    pass_test "PR3F2_R11_3" "1-of-2 pre-existing isolation manifest collision exits 2, preserves lab manifest, and creates zero int manifest"
else
    fail_test "PR3F2_R11_3" "1-of-2 isolation manifest collision failed preservation check (rc=${r11_3_rc})"
fi
rm -f "$LAB_PRE"

# R11.4: Partial startup in real isolation runner cleans up BOTH current-run manifests & owned volumes cleanly
: > "$R10_LOG"
rm -f "${R10_DIR}/vol_r11_4"
r11_4_rc=0; r11_4_out=""
r11_4_out="$(MOCK_CREATE_VOL_MARKER="${R10_DIR}/vol_r11_4" IT_RUN_ID="r11isopart" KIQ_DOCKER_BIN="${R10_DIR}/docker" KIQ_STATE_DIR="$R10_STATE" \
    "${R10_REPO}/tests/integration/run_pr03_isolation_tests.sh" 2>&1)" || r11_4_rc=$?
if [ "$r11_4_rc" -eq 1 ] && printf "%s" "$r11_4_out" | grep -q "CLEANUP_FAILED=false" && \
   grep -q "volume rm kiq-pr03-int-r11isopart_kraft-broker-1-data" "$R10_LOG" && \
   [ ! -e "${R10_STATE}/runs/kiq-pr03-int-r11isopart.run-manifest.json" ] && \
   [ ! -e "${R10_STATE}/runs/kiq-pr03-lab-r11isopart.run-manifest.json" ]; then
    pass_test "PR3F2_R11_4" "Partial startup in real isolation runner purges owned int volume and removes both current-run manifests"
else
    fail_test "PR3F2_R11_4" "Isolation partial startup real cleanup failed (rc=${r11_4_rc})"
fi

# R11.5: Real stop-cluster.sh cleanup failure (volume rm fails) preserves current-run manifest and exits 1 with CLEANUP_FAILED=true
rm -f "${R10_DIR}/vol_r11_5"
r11_5_rc=0; r11_5_out=""
r11_5_out="$(MOCK_CREATE_VOL_MARKER="${R10_DIR}/vol_r11_5" MOCK_VOL_RM_FAIL=true IT_RUN_ID="r11cfail" KIQ_DOCKER_BIN="${R10_DIR}/docker" KIQ_STATE_DIR="$R10_STATE" \
    "${R10_REPO}/tests/integration/run_pr03_security_tests.sh" 2>&1)" || r11_5_rc=$?
if [ "$r11_5_rc" -eq 1 ] && printf "%s" "$r11_5_out" | grep -q "CLEANUP_FAILED=true" && \
   [ -f "${R10_STATE}/runs/kiq-pr03-sec-r11cfail.run-manifest.json" ]; then
    pass_test "PR3F2_R11_5" "Real stop-cluster.sh cleanup failure preserves current-run manifest and reports CLEANUP_FAILED=true"
else
    fail_test "PR3F2_R11_5" "Cleanup failure did not preserve current-run manifest (rc=${r11_5_rc})"
fi
rm -f "${R10_STATE}/runs/kiq-pr03-sec-r11cfail.run-manifest.json"

# R11.6: kiq_remove_owned_run_manifest refuses to remove foreign manifest AND propagates unlink failure
FOREIGN_MF="${R10_STATE}/runs/foreign.run-manifest.json"
printf '{"schema_version":1,"owned_by_current_run":true,"run_id":"other-run","project":"kiq-pr03-sec-other","repo_root":"%s","docker_daemon_id":"daemon-r10","runtime_mode":"kraft"}\n' "$R10_REPO" > "$FOREIGN_MF"
r11_6_ok=true
env -i PATH="$PATH" HOME="$HOME" KIQ_DOCKER_BIN="${R10_DIR}/docker" KIQ_STATE_DIR="$R10_STATE" \
    KAFKA_RUNTIME=kraft ENVIRONMENT=resilience-lab bash -c '
    . "'"${R10_REPO}"'/scripts/lib/runtime.sh"
    kiq_load_runtime_config && kiq_validate_config
    kiq_remove_owned_run_manifest "'"${FOREIGN_MF}"'" "my-run" "kiq-pr03-sec-mine" "kraft"
' >/dev/null 2>&1 && r11_6_ok=false
[ -f "$FOREIGN_MF" ] || r11_6_ok=false
# Now test unlink failure propagation on an OWNED manifest in read-only dir
RO_SUB="${TMP_BASE}/ro_mf_dir"
mkdir -p -m 0700 "$RO_SUB"
OWNED_RO_MF="${RO_SUB}/owned.run-manifest.json"
env -i PATH="$PATH" HOME="$HOME" KIQ_DOCKER_BIN="${R10_DIR}/docker" KIQ_STATE_DIR="$R10_STATE" \
    KAFKA_RUNTIME=kraft ENVIRONMENT=resilience-lab bash -c '
    . "'"${R10_REPO}"'/scripts/lib/runtime.sh"
    kiq_load_runtime_config && kiq_validate_config
    kiq_write_run_manifest "'"${OWNED_RO_MF}"'" "ro-run" "kiq-pr03-sec-ro" "daemon-r10" "kraft"
' >/dev/null 2>&1 || r11_6_ok=false
chmod 500 "$RO_SUB"
env -i PATH="$PATH" HOME="$HOME" KIQ_DOCKER_BIN="${R10_DIR}/docker" KIQ_STATE_DIR="$R10_STATE" \
    KAFKA_RUNTIME=kraft ENVIRONMENT=resilience-lab bash -c '
    . "'"${R10_REPO}"'/scripts/lib/runtime.sh"
    kiq_load_runtime_config && kiq_validate_config
    kiq_remove_owned_run_manifest "'"${OWNED_RO_MF}"'" "ro-run" "kiq-pr03-sec-ro" "kraft"
' >/dev/null 2>&1 && r11_6_ok=false
chmod 700 "$RO_SUB"
if [ "$r11_6_ok" = "true" ]; then
    pass_test "PR3F2_R11_6" "kiq_remove_owned_run_manifest refuses foreign manifests and propagates unlink failures"
else
    fail_test "PR3F2_R11_6" "Owned manifest removal guard or error propagation failed"
fi
rm -f "$FOREIGN_MF"

# ==============================================================================
# R12 & R14 — Durable Credential State Machine, Lock, Managed History & Verify
# ==============================================================================
R12_DIR="${TMP_BASE}/r12"
R12_STATE="${TMP_BASE}/r12_state"
R12_KAFKA="${TMP_BASE}/r12_kafka"
R12_LOG="${R12_DIR}/docker.log"
mkdir -p "$R12_DIR" "$R12_STATE" "$R12_KAFKA"
: > "${R12_KAFKA}/users.txt"
: > "${R12_KAFKA}/acls.txt"

make_mock_bin "$R12_DIR" "docker" '
printf "%s\n" "$*" >> "'"${R12_LOG}"'"
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.30.0"; exit 0; fi
if [ "$1" = "info" ] && [[ "$*" == *"{{.ID}}"* ]]; then echo "daemon-r12"; exit 0; fi
if [ "$1" = "ps" ]; then
    if [[ "$*" == *"|"* ]]; then
        echo "c1|'"${REPO_ROOT}"'|kafka-1|kraft|'"${REPO_ROOT}"'/docker-compose.kraft.yml"
    fi
    exit 0
fi
if [ "$1" = "volume" ] && [ "$2" = "ls" ]; then exit 0; fi
if [ "$1" = "compose" ] && [[ "$*" == *"exec"* ]]; then
    if [[ "$*" == *"kafka-configs"*"--describe"*"--entity-type users"* ]]; then
        while IFS= read -r u; do
            [ -z "$u" ] && continue
            printf "SCRAM credential configs for user-principal \x27%s\x27 are SCRAM-SHA-512=iterations=8192\n" "$u"
        done < "'"${R12_KAFKA}"'/users.txt"
        exit 0
    fi
    if [[ "$*" == *"kafka-configs"*"--alter"*"--add-config-file /dev/stdin"* ]]; then
        cat >/dev/null || true
        [ "${MOCK_SCRAM_ADD_FAIL:-false}" = "true" ] && { echo "ERROR: simulated SCRAM add failure" >&2; exit 1; }
        [ "${MOCK_NOOP_CLI:-false}" = "true" ] && exit 0
        u="$(printf "%s\n" "$@" | awk "\$0==\"--entity-name\"{getline; print; exit}")"
        grep -qx "$u" "'"${R12_KAFKA}"'/users.txt" || printf "%s\n" "$u" >> "'"${R12_KAFKA}"'/users.txt"
        exit 0
    fi
    if [[ "$*" == *"kafka-configs"*"--alter"*"--delete-config SCRAM-SHA-512"* ]]; then
        [ "${MOCK_SCRAM_DEL_FAIL:-false}" = "true" ] && { echo "ERROR: simulated SCRAM delete failure" >&2; exit 1; }
        u="$(printf "%s\n" "$@" | awk "\$0==\"--entity-name\"{getline; print; exit}")"
        grep -vx "$u" "'"${R12_KAFKA}"'/users.txt" > "'"${R12_KAFKA}"'/users.tmp" || true
        mv "'"${R12_KAFKA}"'/users.tmp" "'"${R12_KAFKA}"'/users.txt"
        exit 0
    fi
    if [[ "$*" == *"kafka-acls"*"--list"* ]]; then
        if [ "${MOCK_MALFORMED_ACL_OUT:-false}" = "true" ]; then
            echo "GARBLED UNRECOGNIZED ACL OUTPUT LINE ???"
            exit 0
        fi
        python3 -c '\''
import sys
from collections import defaultdict
by_res = defaultdict(list)
with open(sys.argv[1]) as f:
    for line in f:
        line = line.strip()
        if not line: continue
        p, rt, rn, pt, op, host, perm = line.split("|")
        by_res[(rt, rn, pt)].append((p, host, op, perm))
for (rt, rn, pt), items in sorted(by_res.items()):
    print(f"Current ACLs for resource `ResourcePattern(resourceType={rt}, name={rn}, patternType={pt})`:")
    for p, host, op, perm in sorted(set(items)):
        print(f" \t(principal={p}, host={host}, operation={op}, permissionType={perm})")
'\'' "'"${R12_KAFKA}"'/acls.txt"
        exit 0
    fi
    if [[ "$*" == *"kafka-acls"*"--add"* ]] || [[ "$*" == *"kafka-acls"*"--remove"* ]]; then
        if [[ "$*" == *"--remove"* ]] && [ "${MOCK_ACL_REM_FAIL:-false}" = "true" ]; then
            echo "ERROR: simulated ACL removal failure" >&2; exit 1
        fi
        if [[ "$*" == *"--add"* ]] && [ "${MOCK_ACL_ADD_FAIL:-false}" = "true" ]; then
            echo "ERROR: simulated ACL add failure" >&2; exit 1
        fi
        [ "${MOCK_NOOP_CLI:-false}" = "true" ] && exit 0
        python3 -c '\''
import sys
args = sys.argv[2:]
acl_file = sys.argv[1]
mode = "add" if "--add" in args else "remove"
def g(flag, default=""): return args[args.index(flag)+1] if flag in args else default
p = g("--allow-principal") or g("--deny-principal")
perm = "ALLOW" if "--allow-principal" in args else "DENY"
host = g("--allow-host") or g("--deny-host") or "*"
op_map = {"Read":"READ","Write":"WRITE","Create":"CREATE","Delete":"DELETE","Alter":"ALTER","Describe":"DESCRIBE","DescribeConfigs":"DESCRIBE_CONFIGS","AlterConfigs":"ALTER_CONFIGS","IdempotentWrite":"IDEMPOTENT_WRITE","All":"ALL"}
op = op_map.get(g("--operation"), g("--operation").upper())
pt = g("--resource-pattern-type", "literal").upper()
if "--cluster" in args: rt, rn = "CLUSTER", "kafka-cluster"
elif "--topic" in args: rt, rn = "TOPIC", g("--topic")
elif "--group" in args: rt, rn = "GROUP", g("--group")
elif "--transactional-id" in args: rt, rn = "TRANSACTIONAL_ID", g("--transactional-id")
else: sys.exit(1)
row = f"{p}|{rt}|{rn}|{pt}|{op}|{host}|{perm}"
with open(acl_file) as f: lines = [l.strip() for l in f if l.strip()]
if mode == "add":
    if row not in lines: lines.append(row)
else:
    lines = [l for l in lines if l != row]
with open(acl_file, "w") as f:
    for l in lines: f.write(l + "\n")
'\'' "'"${R12_KAFKA}"'/acls.txt" "$@"
        exit 0
    fi
fi
exit 0
'

# Bootstrap secrets & initial apply cleanly
KIQ_DOCKER_BIN="${R12_DIR}/docker" KIQ_STATE_DIR="$R12_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/security-bootstrap.sh" --init >/dev/null
R12_SEC="${R12_STATE}/secrets/daemon-r12/kiq-integration"
R12_PSTATE="${R12_SEC}/credentials/principal-state.json"
printf "User:ext-auditor|TOPIC|audit.|PREFIXED|READ|*|ALLOW\n" >> "${R12_KAFKA}/acls.txt"
KIQ_DOCKER_BIN="${R12_DIR}/docker" KIQ_STATE_DIR="$R12_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --apply >/dev/null

# R12.1: Revocation state persistence failure (read-only credentials dir) aborts with ZERO Kafka changes
: > "$R12_LOG"
chmod 500 "${R12_SEC}/credentials"
r12_1_rc=0
KIQ_DOCKER_BIN="${R12_DIR}/docker" KIQ_STATE_DIR="$R12_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --revoke-user app-a-producer >/dev/null 2>&1 || r12_1_rc=$?
chmod 700 "${R12_SEC}/credentials"
if [ "$r12_1_rc" -ne 0 ] && ! grep -q "delete-config SCRAM-SHA-512" "$R12_LOG" && \
   grep -qx "app-a-producer" "${R12_KAFKA}/users.txt"; then
    pass_test "PR3F2_R12_1" "Revocation state persistence failure aborts BEFORE any Kafka SCRAM or ACL mutation"
else
    fail_test "PR3F2_R12_1" "Revocation mutated Kafka despite state persistence failure (rc=${r12_1_rc})"
fi

# R12.2: Failure immediately after SCRAM deletion (ACL removal fails) leaves REVOCATION_PENDING on disk!
r12_2_rc=0
MOCK_ACL_REM_FAIL=true KIQ_DOCKER_BIN="${R12_DIR}/docker" KIQ_STATE_DIR="$R12_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --revoke-user app-a-producer >/dev/null 2>&1 || r12_2_rc=$?
st_after_fail="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["principals"]["app-a-producer"]["status"])' "$R12_PSTATE")"
if [ "$r12_2_rc" -ne 0 ] && [ "$st_after_fail" = "REVOCATION_PENDING" ] && \
   ! grep -qx "app-a-producer" "${R12_KAFKA}/users.txt" && \
   grep -q "^User:app-a-producer|" "${R12_KAFKA}/acls.txt"; then
    pass_test "PR3F2_R12_2" "Interrupted revocation after SCRAM deletion persists REVOCATION_PENDING fail-closed"
else
    fail_test "PR3F2_R12_2" "Interrupted revocation did not record REVOCATION_PENDING (rc=${r12_2_rc}, st=${st_after_fail})"
fi

# R12.3: Restart / normal --apply after interrupted revocation does NOT recreate user — finishes revocation -> REVOKED!
KIQ_DOCKER_BIN="${R12_DIR}/docker" KIQ_STATE_DIR="$R12_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --apply >/dev/null
st_after_apply="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["principals"]["app-a-producer"]["status"])' "$R12_PSTATE")"
if [ "$st_after_apply" = "REVOKED" ] && \
   ! grep -qx "app-a-producer" "${R12_KAFKA}/users.txt" && \
   ! grep -q "^User:app-a-producer|" "${R12_KAFKA}/acls.txt" && \
   KIQ_DOCKER_BIN="${R12_DIR}/docker" KIQ_STATE_DIR="$R12_STATE" ENVIRONMENT=integration \
       "${REPO_ROOT}/scripts/acl-bootstrap.sh" --verify >/dev/null; then
    pass_test "PR3F2_R12_3" "Normal --apply after interrupted revocation finishes cleanup idempotently and transitions REVOCATION_PENDING -> REVOKED"
else
    fail_test "PR3F2_R12_3" "Restart after interrupted revocation reversed revocation or failed (st=${st_after_apply})"
fi

# R12.4: Concurrent apply/revoke serialized by shared daemon+project lifecycle lock (zero Kafka calls while locked)
mkdir -p "${R12_STATE}/identities/daemon-r12"
printf '{"project":"kiq-integration","docker_daemon_id":"daemon-r12","operation":"acl-revoke","pid":99999,"owner_token":"other-op"}\n' \
    > "${R12_STATE}/identities/daemon-r12/kiq-integration.init.lock"
: > "$R12_LOG"
r12_4_rc=0
KIQ_DOCKER_BIN="${R12_DIR}/docker" KIQ_STATE_DIR="$R12_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --apply >/dev/null 2>&1 || r12_4_rc=$?
rm -f "${R12_STATE}/identities/daemon-r12/kiq-integration.init.lock"
if [ "$r12_4_rc" -ne 0 ] && ! grep -q "exec -T" "$R12_LOG"; then
    pass_test "PR3F2_R12_4" "Concurrent acl-bootstrap mutation rejected by shared lifecycle lock with zero Kafka calls"
else
    fail_test "PR3F2_R12_4" "Concurrent acl-bootstrap bypassed shared lifecycle lock (rc=${r12_4_rc})"
fi

# R12.5: Nested startup ACL provisioning (parent holds lifecycle lock) re-enters cleanly without deadlock & preserves parent lock
r12_5_ok=true
env -i PATH="$PATH" HOME="$HOME" KIQ_DOCKER_BIN="${R12_DIR}/docker" KIQ_STATE_DIR="$R12_STATE" ENVIRONMENT=integration bash -c '
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"
    . "'"${REPO_ROOT}"'/scripts/lib/kraft-storage.sh"
    kiq_load_runtime_config && kiq_validate_config
    kiq_kraft_acquire_lifecycle_lock "daemon-r12" "kiq-integration" "start"
    "'"${REPO_ROOT}"'/scripts/acl-bootstrap.sh" --apply >/dev/null
    # Parent lock MUST still exist after child exits!
    [ -f "$KIQ_KRAFT_LOCK_HELD_FILE" ]
    kiq_kraft_release_lifecycle_lock
' >/dev/null 2>&1 || r12_5_ok=false
if [ "$r12_5_ok" = "true" ]; then
    pass_test "PR3F2_R12_5" "Nested start-cluster.sh -> acl-bootstrap.sh re-enters lifecycle lock without deadlock and preserves parent lock"
else
    fail_test "PR3F2_R12_5" "Nested startup ACL provisioning deadlocked or broke parent lock"
fi

# R12.6: Interrupted re-enrollment leaves REENROLLMENT_PENDING; normal --apply fails closed (cannot silently activate!)
r12_6_rc=0
MOCK_ACL_ADD_FAIL=true KIQ_DOCKER_BIN="${R12_DIR}/docker" KIQ_STATE_DIR="$R12_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --reenroll-user app-a-producer --confirm-reenroll app-a-producer >/dev/null 2>&1 || r12_6_rc=$?
st_re_pend="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["principals"]["app-a-producer"]["status"])' "$R12_PSTATE")"
r12_6_apply_rc=0; r12_6_apply_out=""
r12_6_apply_out="$(KIQ_DOCKER_BIN="${R12_DIR}/docker" KIQ_STATE_DIR="$R12_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --apply 2>&1)" || r12_6_apply_rc=$?
if [ "$r12_6_rc" -ne 0 ] && [ "$st_re_pend" = "REENROLLMENT_PENDING" ] && \
   [ "$r12_6_apply_rc" -ne 0 ] && printf "%s" "$r12_6_apply_out" | grep -q "REENROLLMENT_PENDING"; then
    pass_test "PR3F2_R12_6" "Interrupted re-enrollment persists REENROLLMENT_PENDING and normal --apply refuses silent activation"
else
    fail_test "PR3F2_R12_6" "Interrupted re-enrollment was not guarded (rc=${r12_6_rc}, st=${st_re_pend}, apply_rc=${r12_6_apply_rc})"
fi

# R12.7: Explicit re-enrollment recovers cleanly from REENROLLMENT_PENDING -> ACTIVE and passes --verify
KIQ_DOCKER_BIN="${R12_DIR}/docker" KIQ_STATE_DIR="$R12_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --reenroll-user app-a-producer --confirm-reenroll app-a-producer >/dev/null
st_active="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["principals"]["app-a-producer"]["status"])' "$R12_PSTATE")"
if [ "$st_active" = "ACTIVE" ] && \
   KIQ_DOCKER_BIN="${R12_DIR}/docker" KIQ_STATE_DIR="$R12_STATE" ENVIRONMENT=integration \
       "${REPO_ROOT}/scripts/acl-bootstrap.sh" --verify >/dev/null; then
    pass_test "PR3F2_R12_7" "Explicit authorized re-enrollment recovers from REENROLLMENT_PENDING -> ACTIVE and passes --verify"
else
    fail_test "PR3F2_R12_7" "Explicit re-enrollment recovery failed (st=${st_active})"
fi

# R12.8: Foreign daemon/project or malformed or world-readable principal-state.json fails closed BEFORE Kafka mutation
cp "$R12_PSTATE" "${TMP_BASE}/pstate.bak"
r12_8_ok=true
# Foreign daemon
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); d["docker_daemon_id"]="daemon-FOREIGN"; json.dump(d,open(sys.argv[1],"w"))' "$R12_PSTATE"
chmod 600 "$R12_PSTATE"
KIQ_DOCKER_BIN="${R12_DIR}/docker" KIQ_STATE_DIR="$R12_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --apply >/dev/null 2>&1 && r12_8_ok=false
# Malformed JSON
printf "{BAD JSON\n" > "$R12_PSTATE"
chmod 600 "$R12_PSTATE"
KIQ_DOCKER_BIN="${R12_DIR}/docker" KIQ_STATE_DIR="$R12_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --apply >/dev/null 2>&1 && r12_8_ok=false
# World-readable 0644
cp "${TMP_BASE}/pstate.bak" "$R12_PSTATE"
chmod 644 "$R12_PSTATE"
KIQ_DOCKER_BIN="${R12_DIR}/docker" KIQ_STATE_DIR="$R12_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --apply >/dev/null 2>&1 && r12_8_ok=false
cp "${TMP_BASE}/pstate.bak" "$R12_PSTATE"
chmod 600 "$R12_PSTATE"
if [ "$r12_8_ok" = "true" ]; then
    pass_test "PR3F2_R12_8" "Foreign, malformed, and world-readable principal-state.json all rejected fail-closed"
else
    fail_test "PR3F2_R12_8" "Invalid principal-state.json was accepted"
fi

# R14.1: Entire application (app-b) removed from policy -> managed history reconciles & deletes app-b SCRAM + ACLs while preserving User:ext-auditor
cat > "${TMP_BASE}/policy_no_appb.yml" <<'EOF'
schema_version: 1
system_principals:
  admin: kiq-admin
  broker: kiq-broker
  operator: kiq-operator
  readiness: kiq-readiness
  monitor: kiq-monitor
readiness_scope:
  topic_prefix: kiq-readiness-probe-
  consumer_group_prefix: kiq-readiness-probe-
applications:
  app-a:
    producer_principal: app-a-producer
    consumer_principal: app-a-consumer
    topic_prefix: app-a.
    consumer_group_prefix: app-a.
    transactional_id_prefix: app-a.
EOF
KIQ_DOCKER_BIN="${R12_DIR}/docker" KIQ_STATE_DIR="$R12_STATE" ENVIRONMENT=integration \
    KIQ_PRINCIPALS_POLICY_FILE="${TMP_BASE}/policy_no_appb.yml" \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --apply >/dev/null
if ! grep -qx "app-b-producer" "${R12_KAFKA}/users.txt" && \
   ! grep -qx "app-b-consumer" "${R12_KAFKA}/users.txt" && \
   ! grep -q "^User:app-b-" "${R12_KAFKA}/acls.txt" && \
   grep -q "^User:ext-auditor|TOPIC|audit\.|PREFIXED|READ|" "${R12_KAFKA}/acls.txt" && \
   KIQ_DOCKER_BIN="${R12_DIR}/docker" KIQ_STATE_DIR="$R12_STATE" ENVIRONMENT=integration \
       KIQ_PRINCIPALS_POLICY_FILE="${TMP_BASE}/policy_no_appb.yml" \
       "${REPO_ROOT}/scripts/acl-bootstrap.sh" --verify >/dev/null; then
    pass_test "PR3F2_R14_1" "Removing entire application (app-b) reconciles/removes its SCRAM & ACLs via managed history while preserving admin ACLs"
else
    fail_test "PR3F2_R14_1" "Removed application left stale SCRAM/ACLs or disturbed unrelated admin ACL"
fi

# R14.2: Principal renamed (app-a-producer -> app-a-writer) removes old principal & provisions new cleanly
cat > "${TMP_BASE}/policy_renamed.yml" <<'EOF'
schema_version: 1
system_principals:
  admin: kiq-admin
  broker: kiq-broker
  operator: kiq-operator
  readiness: kiq-readiness
  monitor: kiq-monitor
readiness_scope:
  topic_prefix: kiq-readiness-probe-
  consumer_group_prefix: kiq-readiness-probe-
applications:
  app-a:
    producer_principal: app-a-writer
    consumer_principal: app-a-consumer
    topic_prefix: app-a.
    consumer_group_prefix: app-a.
    transactional_id_prefix: app-a.
EOF
# Seed password & isolated per-principal client bundle for newly named app-a-writer (as security-bootstrap would)
python3 -c '
import base64, hashlib, json, os, secrets, shutil, sys
p, sec_dir = sys.argv[1], sys.argv[2]
d = json.load(open(p))
pw = secrets.token_urlsafe(24)
salt = secrets.token_bytes(24)
d["principals"]["app-a-writer"] = {
    "password": pw, "iterations": 8192,
    "salt_b64": base64.b64encode(salt).decode(),
    "salted_password_b64": base64.b64encode(hashlib.pbkdf2_hmac("sha512", pw.encode(), salt, 8192)).decode(),
}
json.dump(d, open(p, "w"), indent=2)
bp_dir = os.path.join(sec_dir, "clients", "by-principal", "app-a-writer")
os.makedirs(bp_dir, mode=0o700, exist_ok=True)
os.chmod(bp_dir, 0o700)
shutil.copy2(os.path.join(sec_dir, "clients", "truststore.p12"), os.path.join(bp_dir, "truststore.p12"))
os.chmod(os.path.join(bp_dir, "truststore.p12"), 0o600)
for fn in ("client.properties", "app-a-writer.properties"):
    fp = os.path.join(bp_dir, fn)
    with open(fp, "w") as f:
        f.write("security.protocol=SASL_SSL\n")
    os.chmod(fp, 0o600)
' "${R12_SEC}/credentials/principals.secret.json" "${R12_SEC}"
chmod 600 "${R12_SEC}/credentials/principals.secret.json"
KIQ_DOCKER_BIN="${R12_DIR}/docker" KIQ_STATE_DIR="$R12_STATE" ENVIRONMENT=integration \
    KIQ_PRINCIPALS_POLICY_FILE="${TMP_BASE}/policy_renamed.yml" \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --apply >/dev/null
if ! grep -qx "app-a-producer" "${R12_KAFKA}/users.txt" && \
   ! grep -q "^User:app-a-producer|" "${R12_KAFKA}/acls.txt" && \
   grep -qx "app-a-writer" "${R12_KAFKA}/users.txt" && \
   grep -q "^User:app-a-writer|TOPIC|app-a\.|PREFIXED|WRITE|" "${R12_KAFKA}/acls.txt"; then
    pass_test "PR3F2_R14_2" "Renaming principal revokes old app-a-producer SCRAM/ACLs and activates app-a-writer cleanly"
else
    fail_test "PR3F2_R14_2" "Renamed principal left obsolete credentials or ACLs behind"
fi

# R14.3: Narrowed namespace (app-a. -> app-a.orders.) removes broad app-a. ACLs while preserving admin ACLs
sed 's/app-a\./app-a.orders./g' "${TMP_BASE}/policy_renamed.yml" > "${TMP_BASE}/policy_narrowed.yml"
KIQ_DOCKER_BIN="${R12_DIR}/docker" KIQ_STATE_DIR="$R12_STATE" ENVIRONMENT=integration \
    KIQ_PRINCIPALS_POLICY_FILE="${TMP_BASE}/policy_narrowed.yml" \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --apply >/dev/null
if ! grep -q "|app-a\.|" "${R12_KAFKA}/acls.txt" && \
   grep -q "|app-a\.orders\.|" "${R12_KAFKA}/acls.txt" && \
   grep -q "^User:ext-auditor|" "${R12_KAFKA}/acls.txt"; then
    pass_test "PR3F2_R14_3" "Narrowing namespace removes broad app-a. ACLs and preserves unrelated admin ACLs"
else
    fail_test "PR3F2_R14_3" "Namespace narrowing left stale broad ACLs"
fi

# R14.4: Unrecognized/malformed kafka-acls --list output fails closed in BOTH --verify and --apply
r14_4_ok=true
MOCK_MALFORMED_ACL_OUT=true KIQ_DOCKER_BIN="${R12_DIR}/docker" KIQ_STATE_DIR="$R12_STATE" ENVIRONMENT=integration \
    KIQ_PRINCIPALS_POLICY_FILE="${TMP_BASE}/policy_narrowed.yml" \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --verify >/dev/null 2>&1 && r14_4_ok=false
MOCK_MALFORMED_ACL_OUT=true KIQ_DOCKER_BIN="${R12_DIR}/docker" KIQ_STATE_DIR="$R12_STATE" ENVIRONMENT=integration \
    KIQ_PRINCIPALS_POLICY_FILE="${TMP_BASE}/policy_narrowed.yml" \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --apply >/dev/null 2>&1 && r14_4_ok=false
if [ "$r14_4_ok" = "true" ]; then
    pass_test "PR3F2_R14_4" "Unrecognized/malformed kafka-acls --list output rejected fail-closed (never silently ignored)"
else
    fail_test "PR3F2_R14_4" "Malformed kafka-acls output was silently ignored"
fi

# R14.5: Silent no-op CLI mutation (exits 0 without changing live state) caught by post-apply verification!
grep -v "^User:app-a-writer|TOPIC|app-a\.orders\.|PREFIXED|WRITE|" "${R12_KAFKA}/acls.txt" > "${R12_KAFKA}/acls.tmp"
mv "${R12_KAFKA}/acls.tmp" "${R12_KAFKA}/acls.txt"
r14_5_rc=0; r14_5_out=""
r14_5_out="$(MOCK_NOOP_CLI=true KIQ_DOCKER_BIN="${R12_DIR}/docker" KIQ_STATE_DIR="$R12_STATE" ENVIRONMENT=integration \
    KIQ_PRINCIPALS_POLICY_FILE="${TMP_BASE}/policy_narrowed.yml" \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --apply 2>&1)" || r14_5_rc=$?
if [ "$r14_5_rc" -ne 0 ] && printf "%s" "$r14_5_out" | grep -q "Post-apply verification FAILED"; then
    pass_test "PR3F2_R14_5" "Silent no-op CLI mutation caught by mandatory post-apply live verification"
else
    fail_test "PR3F2_R14_5" "Silent no-op CLI mutation was not caught (rc=${r14_5_rc})"
fi

# R14.6: Repeated idempotent --apply performs zero SCRAM alters and zero ACL adds/removes
KIQ_DOCKER_BIN="${R12_DIR}/docker" KIQ_STATE_DIR="$R12_STATE" ENVIRONMENT=integration \
    KIQ_PRINCIPALS_POLICY_FILE="${TMP_BASE}/policy_narrowed.yml" \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --apply >/dev/null
: > "$R12_LOG"
KIQ_DOCKER_BIN="${R12_DIR}/docker" KIQ_STATE_DIR="$R12_STATE" ENVIRONMENT=integration \
    KIQ_PRINCIPALS_POLICY_FILE="${TMP_BASE}/policy_narrowed.yml" \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --apply >/dev/null
muts="$(grep -cE "(--alter|--add|--remove)" "$R12_LOG" || true)"
if [ "$muts" -eq 0 ]; then
    pass_test "PR3F2_R14_6" "Repeated idempotent --apply executes zero SCRAM/ACL mutations and passes post-apply verify"
else
    fail_test "PR3F2_R14_6" "Repeated --apply performed unexpected mutations (count=${muts})"
fi

# ==============================================================================
# R13 — Complete Environment Identity Validation (5 cases)
# ==============================================================================
R13_STATE="${TMP_BASE}/r13_state"
mkdir -p "$R13_STATE"
env -i PATH="$PATH" HOME="$HOME" KIQ_STATE_DIR="$R13_STATE" ENVIRONMENT=integration bash -c '
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; . "'"${REPO_ROOT}"'/scripts/lib/environment.sh"
    kiq_load_runtime_config && kiq_validate_config
    kiq_env_prepare_manifest "daemon-r13" "ValidKraftCid123456789"
    kiq_env_finalize_manifest "daemon-r13" "ValidKraftCid123456789" "initialized"
'
R13_MF="${R13_STATE}/environments/daemon-r13/kiq-integration.json"
cp "$R13_MF" "${TMP_BASE}/r13_int.bak"

# R13.1: Initialized KRaft manifest with empty cluster_id rejected fail-closed
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); d["cluster_id"]=""; json.dump(d,open(sys.argv[1],"w"))' "$R13_MF"
r13_1_err=""
if ! r13_1_err="$(env -i PATH="$PATH" HOME="$HOME" KIQ_STATE_DIR="$R13_STATE" ENVIRONMENT=integration bash -c '
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; . "'"${REPO_ROOT}"'/scripts/lib/environment.sh"
    kiq_load_runtime_config && kiq_validate_config
    kiq_env_validate_manifest "'"${R13_MF}"'" "daemon-r13" ""
' 2>&1)" && printf "%s" "$r13_1_err" | grep -q "missing required cluster_id"; then
    pass_test "PR3F2_R13_1" "Initialized KRaft environment manifest with empty cluster_id rejected fail-closed"
else
    fail_test "PR3F2_R13_1" "Empty cluster_id on initialized KRaft manifest was accepted"
fi

# R13.2: Malformed cluster_id (wrong length & banned example ID) rejected fail-closed
r13_2_ok=true
for bad_cid in "short-id" "MkU3OEVBNTcwNTJENDM2Qk"; do
    python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); d["cluster_id"]=sys.argv[2]; json.dump(d,open(sys.argv[1],"w"))' "$R13_MF" "$bad_cid"
    env -i PATH="$PATH" HOME="$HOME" KIQ_STATE_DIR="$R13_STATE" ENVIRONMENT=integration bash -c '
        . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; . "'"${REPO_ROOT}"'/scripts/lib/environment.sh"
        kiq_load_runtime_config && kiq_validate_config
        kiq_env_validate_manifest "'"${R13_MF}"'" "daemon-r13" ""
    ' >/dev/null 2>&1 && r13_2_ok=false
done
cp "${TMP_BASE}/r13_int.bak" "$R13_MF"
if [ "$r13_2_ok" = "true" ]; then
    pass_test "PR3F2_R13_2" "Malformed and banned example Cluster IDs in manifest rejected fail-closed"
else
    fail_test "PR3F2_R13_2" "Malformed Cluster ID was accepted"
fi

# R13.3: Unauthorized external published port drift rejected
r13_3_err=""
if ! r13_3_err="$(env -i PATH="$PATH" HOME="$HOME" KIQ_STATE_DIR="$R13_STATE" ENVIRONMENT=integration EXTERNAL_KAFKA_1_PORT=19999 bash -c '
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; . "'"${REPO_ROOT}"'/scripts/lib/environment.sh"
    kiq_load_runtime_config && kiq_validate_config
    kiq_env_validate_manifest "'"${R13_MF}"'" "daemon-r13" ""
' 2>&1)" && printf "%s" "$r13_3_err" | grep -q "Published port inventory drift rejected"; then
    pass_test "PR3F2_R13_3" "Unauthorized external published port drift (19999 vs 19092) rejected fail-closed"
else
    fail_test "PR3F2_R13_3" "External published port drift was not detected"
fi

# R13.4: Unauthorized auxiliary-service port drift in plaintext local-dev rejected
env -i PATH="$PATH" HOME="$HOME" KIQ_STATE_DIR="$R13_STATE" ENVIRONMENT=local-dev KAFKA_RUNTIME=kraft bash -c '
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; . "'"${REPO_ROOT}"'/scripts/lib/environment.sh"
    kiq_load_runtime_config && kiq_validate_config
    kiq_env_prepare_manifest "daemon-r13" "LocalDevCid12345678901"
    kiq_env_finalize_manifest "daemon-r13" "LocalDevCid12345678901" "initialized"
'
R13_LD_MF="${R13_STATE}/environments/daemon-r13/kiq-local-dev.json"
r13_4_err=""
if ! r13_4_err="$(env -i PATH="$PATH" HOME="$HOME" KIQ_STATE_DIR="$R13_STATE" ENVIRONMENT=local-dev KAFKA_RUNTIME=kraft KAFKA_UI_HOST_PORT=18888 bash -c '
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; . "'"${REPO_ROOT}"'/scripts/lib/environment.sh"
    kiq_load_runtime_config && kiq_validate_config
    kiq_env_validate_manifest "'"${R13_LD_MF}"'" "daemon-r13" ""
' 2>&1)" && printf "%s" "$r13_4_err" | grep -q "Published port inventory drift rejected"; then
    pass_test "PR3F2_R13_4" "Unauthorized auxiliary-service port drift (KAFKA_UI_HOST_PORT=18888) rejected fail-closed"
else
    fail_test "PR3F2_R13_4" "Auxiliary port drift was not detected"
fi

# R13.5: Valid unchanged manifest passes AND authorized kiq_env_update_ports_manifest cleanly updates ports + effective Compose validates
r13_5_ok=true
env -i PATH="$PATH" HOME="$HOME" KIQ_STATE_DIR="$R13_STATE" ENVIRONMENT=integration bash -c '
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; . "'"${REPO_ROOT}"'/scripts/lib/environment.sh"
    kiq_load_runtime_config && kiq_validate_config
    kiq_env_validate_manifest "'"${R13_MF}"'" "daemon-r13" "ValidKraftCid123456789"
' >/dev/null 2>&1 || r13_5_ok=false
env -i PATH="$PATH" HOME="$HOME" KIQ_STATE_DIR="$R13_STATE" ENVIRONMENT=integration EXTERNAL_KAFKA_1_PORT=19592 EXTERNAL_KAFKA_2_PORT=19593 EXTERNAL_KAFKA_3_PORT=19594 bash -c '
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; . "'"${REPO_ROOT}"'/scripts/lib/environment.sh"
    kiq_load_runtime_config && kiq_validate_config
    kiq_env_update_ports_manifest "daemon-r13"
    kiq_env_validate_manifest "'"${R13_MF}"'" "daemon-r13" "ValidKraftCid123456789"
' >/dev/null 2>&1 || r13_5_ok=false
if [ "$r13_5_ok" = "true" ]; then
    pass_test "PR3F2_R13_5" "Valid unchanged manifest passes and authorized kiq_env_update_ports_manifest transitions ports cleanly"
else
    fail_test "PR3F2_R13_5" "Valid manifest check or authorized port transition failed"
fi

# ==============================================================================
# R15 — Complete Truststore Anchor Inventory & Container Secret Access (5 cases)
# ==============================================================================
# Reuse R12_SEC (already bootstrapped & has principal-state.json!)
R15_MOCK="${TMP_BASE}/r15_mock"
make_mock_bin "$R15_MOCK" "docker" '
if [ "$1" = "info" ] && [[ "$*" == *"{{.ID}}"* ]]; then echo "daemon-r12"; exit 0; fi
if [ "$1" = "ps" ]; then exit 0; fi
if [ "$1" = "image" ] && [ "$2" = "inspect" ]; then exit 1; fi
exit 0
'

# R15.1: Truststore with valid expected CA PLUS unexpected additional rogue CA rejected!
cp "${R12_SEC}/nodes/kafka-1/kafka.truststore.p12" "${TMP_BASE}/r15_ts.bak"
openssl req -x509 -newkey rsa:2048 -nodes -keyout "${TMP_BASE}/extra_ca.key" -out "${TMP_BASE}/extra_ca.crt" \
    -days 30 -subj "/CN=unexpected-rogue-ca" -addext "basicConstraints=critical,CA:TRUE" >/dev/null 2>&1
spw_r15="$(cat "${R12_SEC}/nodes/kafka-1/truststore_creds")"
printf "%s\n" "$spw_r15" | keytool -importcert -noprompt -alias rogue-extra \
    -file "${TMP_BASE}/extra_ca.crt" -keystore "${R12_SEC}/nodes/kafka-1/kafka.truststore.p12" -storetype PKCS12 >/dev/null 2>&1
chmod 600 "${R12_SEC}/nodes/kafka-1/kafka.truststore.p12"
r15_1_err=""
if ! r15_1_err="$(KIQ_DOCKER_BIN="${R15_MOCK}/docker" KIQ_STATE_DIR="$R12_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/security-bootstrap.sh" --validate 2>&1)" && \
   printf "%s" "$r15_1_err" | grep -q "unexpected unauthorized trust anchor"; then
    pass_test "PR3F2_R15_1" "Truststore containing expected CA plus unexpected additional rogue CA rejected fail-closed"
else
    fail_test "PR3F2_R15_1" "Unexpected additional CA inside truststore was accepted"
fi
cp "${TMP_BASE}/r15_ts.bak" "${R12_SEC}/nodes/kafka-1/kafka.truststore.p12"
chmod 600 "${R12_SEC}/nodes/kafka-1/kafka.truststore.p12"

# R15.2: Truststore with ONLY expected CA passes AND --replace-certs preserves principal-state.json & ownership metadata
PSTATE_BEFORE="$(cat "$R12_PSTATE")"
r15_2_ok=true
KIQ_DOCKER_BIN="${R15_MOCK}/docker" KIQ_STATE_DIR="$R12_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/security-bootstrap.sh" --validate >/dev/null 2>&1 || r15_2_ok=false
KIQ_DOCKER_BIN="${R15_MOCK}/docker" KIQ_STATE_DIR="$R12_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/security-bootstrap.sh" --replace-certs >/dev/null 2>&1 || r15_2_ok=false
[ -f "$R12_PSTATE" ] && [ "$(cat "$R12_PSTATE")" = "$PSTATE_BEFORE" ] || r15_2_ok=false
if [ "$r15_2_ok" = "true" ]; then
    pass_test "PR3F2_R15_2" "Clean trust-anchor inventory passes and --replace-certs preserves principal-state.json & ownership metadata"
else
    fail_test "PR3F2_R15_2" "Clean trust-anchor verify or principal-state preservation across --replace-certs failed"
fi

# R15.3-R15.5: Container secret access checks (missing mounted secret, host-readable/container-unreadable, blocked uncached image, authorized)
R15_HOOK="${TMP_BASE}/r15_access_hook.sh"
cat > "$R15_HOOK" <<'EOF'
#!/usr/bin/env bash
node="$1" node_dir="$2" req_files="$3"
case "${MOCK_ACCESS_MODE:-ok}" in
    missing)
        echo "MISSING_SECRET:broker_jaas.conf (container_uid_gid=1000:1000)" >&2
        exit 1 ;;
    unreadable)
        echo "UNREADABLE_SECRET:kafka.keystore.p12 (container_uid_gid=1000:1000)" >&2
        exit 1 ;;
    ok)
        for f in $req_files; do
            [ -f "${node_dir}/${f}" ] && [ -r "${node_dir}/${f}" ] && [ -s "${node_dir}/${f}" ] || exit 1
        done
        exit 0 ;;
esac
EOF
chmod +x "$R15_HOOK"

# R15.3: Missing mounted secret fails with rc=1
r15_3_rc=0; r15_3_out=""
r15_3_out="$(MOCK_ACCESS_MODE=missing KIQ_SEC_CONTAINER_ACCESS_CMD="$R15_HOOK" bash -c '
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; . "'"${REPO_ROOT}"'/scripts/lib/security.sh"
    kiq_sec_verify_container_secret_access "'"${R12_SEC}"'"
' 2>&1)" || r15_3_rc=$?
if [ "$r15_3_rc" -eq 1 ] && printf "%s" "$r15_3_out" | grep -q "MISSING_SECRET:broker_jaas.conf"; then
    pass_test "PR3F2_R15_3" "Missing required mounted secret detected by container secret access verification (exit=1)"
else
    fail_test "PR3F2_R15_3" "Missing mounted secret was not caught (rc=${r15_3_rc})"
fi

# R15.4: Host-readable (0600) but container-unreadable secret fails with rc=1 without leaking secret contents
r15_4_rc=0; r15_4_out=""
r15_4_out="$(MOCK_ACCESS_MODE=unreadable KIQ_SEC_CONTAINER_ACCESS_CMD="$R15_HOOK" bash -c '
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; . "'"${REPO_ROOT}"'/scripts/lib/security.sh"
    kiq_sec_verify_container_secret_access "'"${R12_SEC}"'"
' 2>&1)" || r15_4_rc=$?
if [ "$r15_4_rc" -eq 1 ] && printf "%s" "$r15_4_out" | grep -q "UNREADABLE_SECRET:kafka.keystore.p12" && \
   ! printf "%s" "$r15_4_out" | grep -q "BEGIN PRIVATE KEY"; then
    pass_test "PR3F2_R15_4" "Host-readable but container-unreadable secret rejected cleanly without leaking secret contents"
else
    fail_test "PR3F2_R15_4" "Container-unreadable secret check failed (rc=${r15_4_rc})"
fi

# R15.5: Uncached image returns BLOCKED (rc=3) while authorized readable fixture returns PASS (rc=0)
r15_5_blk=0; r15_5_ok=0
KIQ_DOCKER_BIN="${R15_MOCK}/docker" bash -c '
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; . "'"${REPO_ROOT}"'/scripts/lib/security.sh"
    kiq_sec_verify_container_secret_access "'"${R12_SEC}"'"
' >/dev/null 2>&1 || r15_5_blk=$?
MOCK_ACCESS_MODE=ok KIQ_SEC_CONTAINER_ACCESS_CMD="$R15_HOOK" bash -c '
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; . "'"${REPO_ROOT}"'/scripts/lib/security.sh"
    kiq_sec_verify_container_secret_access "'"${R12_SEC}"'"
' >/dev/null 2>&1 || r15_5_ok=$?
if [ "$r15_5_blk" -eq 3 ] && [ "$r15_5_ok" -eq 0 ]; then
    pass_test "PR3F2_R15_5" "Uncached Kafka image preserves BLOCKED (exit=3) while authorized container secret access returns PASS (exit=0)"
else
    fail_test "PR3F2_R15_5" "Container access BLOCKED/PASS contract failed (blk=${r15_5_blk}, ok=${r15_5_ok})"
fi

printf "\nKIQ-PR03-FIX02 Cross-Component Remediation Summary: passed=%d failed=%d\n" "$PASS_COUNT" "$FAIL_COUNT"
if [ "$FAIL_COUNT" -gt 0 ]; then
    exit 1
fi
exit 0
