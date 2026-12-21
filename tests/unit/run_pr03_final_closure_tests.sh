#!/usr/bin/env bash
# ==============================================================================
# KIQ-PR03 Final Security Boundary Closure Regression Suite (F01, F02, F03)
#
# Targeted executable regressions verifying:
#   - F01 (5 cases): Established principal-state preservation, authorized first
#     and interrupted-first bootstrap, missing state rejection with zero Kafka
#     mutations, schema-v2 field/consistency checks, cert replace/import state
#     preservation, and idempotent repeat --apply.
#   - F02 (5 cases): Interrupted re-enrollment actual Kafka access state —
#     compensating cleanup after SCRAM creation, partial ACL creation, and
#     pre-ACTIVE persistence failure; uncompensated residual-access evidence +
#     guarded revocation recovery; guarded explicit re-enrollment recovery.
#   - F03 (5 cases): Full 6-node (3 controllers + 3 brokers) mounted secret
#     validation, per-principal client truststore rogue-CA and missing-file
#     rejection, private host permission preservation, and strict separation
#     of mock test hooks from genuine live qualification evidence in preflight.
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
TMP_BASE="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/kiq-pr03-final.XXXXXX")" && pwd -P)"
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

printf "=== KIQ-PR03 Final Security Boundary Closure Regression Tests (F01-F03) ===\n"

F_DIR="${TMP_BASE}/f_closure"
F_STATE="${TMP_BASE}/f_state"
F_KAFKA="${TMP_BASE}/f_kafka"
F_LOG="${F_DIR}/docker.log"
mkdir -p "$F_DIR" "$F_STATE" "$F_KAFKA"
: > "${F_KAFKA}/users.txt"
: > "${F_KAFKA}/acls.txt"
: > "${F_KAFKA}/add_acl_count.txt"

make_mock_bin "$F_DIR" "docker" '
printf "%s\n" "$*" >> "'"${F_LOG}"'"
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.30.0"; exit 0; fi
if [ "$1" = "info" ] && [[ "$*" == *"{{.ID}}"* ]]; then echo "daemon-f01"; exit 0; fi
if [ "$1" = "info" ] && [[ "$*" == *"{{.OSType}}"* ]]; then
    echo "linux|arm64|8|17179869184|/var/lib/docker|overlay2|Docker Desktop"
    exit 0
fi
if [ "$1" = "context" ] && [ "$2" = "show" ]; then echo "desktop-linux"; exit 0; fi
if [ "$1" = "context" ] && [ "$2" = "inspect" ]; then echo "unix:///var/run/docker.sock"; exit 0; fi
if [ "$1" = "image" ] && [ "$2" = "inspect" ]; then
    [ "${MOCK_IMAGE_CACHED:-false}" = "true" ] && exit 0
    exit 1
fi
if [ "$1" = "manifest" ] && [ "$2" = "inspect" ]; then exit 0; fi
if [ "$1" = "network" ] && [ "$2" = "ls" ]; then exit 0; fi
if [ "$1" = "ps" ]; then
    if [[ "$*" == *"|"* ]] && [ "${MOCK_NO_CONTAINERS:-false}" != "true" ]; then
        echo "c1|'"${REPO_ROOT}"'|kafka-1|kraft|'"${REPO_ROOT}"'/docker-compose.kraft.yml"
    fi
    exit 0
fi
if [ "$1" = "volume" ] && [ "$2" = "ls" ]; then exit 0; fi
if [ "$1" = "compose" ] && [ "$2" = "-f" ] && [[ "$*" == *"config --quiet"* ]]; then exit 0; fi
if [ "$1" = "compose" ] && [[ "$*" == *"exec"* ]]; then
    if [[ "$*" == *"kafka-configs"*"--describe"*"--entity-type users"* ]]; then
        while IFS= read -r u; do
            [ -z "$u" ] && continue
            printf "SCRAM credential configs for user-principal \x27%s\x27 are SCRAM-SHA-512=iterations=8192\n" "$u"
        done < "'"${F_KAFKA}"'/users.txt"
        exit 0
    fi
    if [[ "$*" == *"kafka-configs"*"--alter"*"--add-config-file /dev/stdin"* ]]; then
        cat >/dev/null || true
        u="$(printf "%s\n" "$@" | awk "\$0==\"--entity-name\"{getline; print; exit}")"
        grep -qx "$u" "'"${F_KAFKA}"'/users.txt" || printf "%s\n" "$u" >> "'"${F_KAFKA}"'/users.txt"
        exit 0
    fi
    if [[ "$*" == *"kafka-configs"*"--alter"*"--delete-config SCRAM-SHA-512"* ]]; then
        [ "${MOCK_SCRAM_DEL_FAIL:-false}" = "true" ] && { echo "ERROR: simulated scram delete fail" >&2; exit 1; }
        u="$(printf "%s\n" "$@" | awk "\$0==\"--entity-name\"{getline; print; exit}")"
        grep -vx "$u" "'"${F_KAFKA}"'/users.txt" > "'"${F_KAFKA}"'/users.tmp" || true
        mv "'"${F_KAFKA}"'/users.tmp" "'"${F_KAFKA}"'/users.txt"
        exit 0
    fi
    if [[ "$*" == *"kafka-acls"*"--list"* ]]; then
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
'\'' "'"${F_KAFKA}"'/acls.txt"
        if [ -n "${MOCK_CHMOD_RO_ON_LIST_COUNT:-}" ] && [ -n "${MOCK_CHMOD_RO_TARGET:-}" ]; then
            cnt_f="'"${F_KAFKA}"'/list_count.txt"
            c="$(cat "$cnt_f" 2>/dev/null || echo 0)"
            c=$((c + 1))
            printf "%s\n" "$c" > "$cnt_f"
            if [ "$c" -eq "${MOCK_CHMOD_RO_ON_LIST_COUNT}" ]; then
                chmod 500 "${MOCK_CHMOD_RO_TARGET}"
            fi
        fi
        exit 0
    fi
    if [[ "$*" == *"kafka-acls"*"--add"* ]] || [[ "$*" == *"kafka-acls"*"--remove"* ]]; then
        if [[ "$*" == *"--remove"* ]] && [ "${MOCK_ACL_REM_FAIL:-false}" = "true" ]; then
            echo "ERROR: simulated acl remove fail" >&2; exit 1
        fi
        if [[ "$*" == *"--add"* ]] && [ -n "${MOCK_FAIL_ON_ADD_N:-}" ]; then
            c="$(cat "'"${F_KAFKA}"'/add_acl_count.txt" 2>/dev/null || echo 0)"
            c=$((c + 1))
            printf "%s\n" "$c" > "'"${F_KAFKA}"'/add_acl_count.txt"
            if [ "$c" -eq "${MOCK_FAIL_ON_ADD_N}" ]; then
                echo "ERROR: simulated acl add failure on call ${c}" >&2
                exit 1
            fi
        fi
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
'\'' "'"${F_KAFKA}"'/acls.txt" "$@"
        exit 0
    fi
fi
exit 0
'

# Match real start-cluster.sh Stage 3: manifest created in state=initializing with empty cluster_id BEFORE security-bootstrap
env -i PATH="$PATH" HOME="$HOME" KIQ_STATE_DIR="$F_STATE" ENVIRONMENT=integration bash -c '
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; . "'"${REPO_ROOT}"'/scripts/lib/environment.sh"
    kiq_load_runtime_config && kiq_validate_config
    kiq_env_prepare_manifest "daemon-f01" ""
'
KIQ_DOCKER_BIN="${F_DIR}/docker" KIQ_STATE_DIR="$F_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/security-bootstrap.sh" --init >/dev/null
F_SEC="${F_STATE}/secrets/daemon-f01/kiq-integration"
F_PSTATE="${F_SEC}/credentials/principal-state.json"

# ==============================================================================
# F01 — Established Principal State Preservation (5 cases)
# ==============================================================================

# F01.1: Authorized new/interrupted-first-bootstrap (state=initializing, partial pre-existing user) succeeds & writes schema-v2 state
printf "kiq-operator\n" > "${F_KAFKA}/users.txt"
KIQ_DOCKER_BIN="${F_DIR}/docker" KIQ_STATE_DIR="$F_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --apply >/dev/null
if [ -f "$F_PSTATE" ] && \
   python3 -c '
import json, sys
st = json.load(open(sys.argv[1]))
assert st["schema_version"] == 2
assert st["principals"]["app-a-producer"]["status"] == "ACTIVE"
assert st["principals"]["app-a-producer"]["kafka_access_state"] == "VERIFIED_ACTIVE"
assert "app-a-producer" in st["managed_principals_history"]
assert len(st["managed_acls"]) > 0
' "$F_PSTATE"; then
    pass_test "PR3F3_F01_1" "Authorized new/interrupted-first-bootstrap environment (state=initializing) succeeds and writes verified schema-v2 principal-state.json"
else
    fail_test "PR3F3_F01_1" "Authorized new environment bootstrap failed"
fi

# Finalize environment manifest to established state='initialized'
env -i PATH="$PATH" HOME="$HOME" KIQ_STATE_DIR="$F_STATE" ENVIRONMENT=integration bash -c '
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; . "'"${REPO_ROOT}"'/scripts/lib/environment.sh"
    kiq_load_runtime_config && kiq_validate_config
    kiq_env_finalize_manifest "daemon-f01" "ValidF01ClusterId12345" "initialized"
'

# F01.2: Established environment (state=initialized) with missing principal-state.json rejected BEFORE any Kafka mutation
cp "$F_PSTATE" "${TMP_BASE}/f01_pstate.bak"
rm -f "$F_PSTATE"
: > "$F_LOG"
f01_2_rc=0; f01_2_out=""
f01_2_out="$(KIQ_DOCKER_BIN="${F_DIR}/docker" KIQ_STATE_DIR="$F_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --apply 2>&1)" || f01_2_rc=$?
f01_2_muts="$(grep -cE "(--alter|--add|--remove)" "$F_LOG" || true)"
if [ "$f01_2_rc" -ne 0 ] && [ "$f01_2_muts" -eq 0 ] && \
   printf "%s" "$f01_2_out" | grep -q "Principal state missing for established environment" && \
   printf "%s" "$f01_2_out" | grep -q "Documented state recovery procedure"; then
    pass_test "PR3F3_F01_2" "Established environment (state=initialized) rejects missing principal-state.json with zero Kafka mutations and recovery instructions"
else
    fail_test "PR3F3_F01_2" "Missing principal-state.json on established environment was not rejected cleanly (rc=${f01_2_rc}, muts=${f01_2_muts})"
fi
cp "${TMP_BASE}/f01_pstate.bak" "$F_PSTATE"
chmod 600 "$F_PSTATE"

# F01.3: Missing principal-state.json after verified revocation (even standalone without manifest) NEVER recreates revoked principal!
KIQ_DOCKER_BIN="${F_DIR}/docker" KIQ_STATE_DIR="$F_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --revoke-user app-a-producer >/dev/null
cp "$F_PSTATE" "${TMP_BASE}/f01_revoked.bak"
rm -f "$F_PSTATE"
mv "${F_STATE}/environments/daemon-f01/kiq-integration.json" "${TMP_BASE}/f01_env_mf.bak"
: > "$F_LOG"
f01_3_rc=0; f01_3_out=""
f01_3_out="$(KIQ_DOCKER_BIN="${F_DIR}/docker" KIQ_STATE_DIR="$F_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --apply 2>&1)" || f01_3_rc=$?
f01_3_muts="$(grep -cE "(--alter|--add|--remove)" "$F_LOG" || true)"
mv "${TMP_BASE}/f01_env_mf.bak" "${F_STATE}/environments/daemon-f01/kiq-integration.json"
if [ "$f01_3_rc" -ne 0 ] && [ "$f01_3_muts" -eq 0 ] && \
   ! grep -qx "app-a-producer" "${F_KAFKA}/users.txt" && \
   ! grep -q "^User:app-a-producer|" "${F_KAFKA}/acls.txt" && \
   printf "%s" "$f01_3_out" | grep -q "established Kafka state detected"; then
    pass_test "PR3F3_F01_3" "Missing principal-state.json after verified revocation rejected fail-closed with zero Kafka mutations (revoked user NOT recreated)"
else
    fail_test "PR3F3_F01_3" "Missing principal-state.json after revocation recreated user or mutated Kafka (rc=${f01_3_rc}, muts=${f01_3_muts})"
fi
cp "${TMP_BASE}/f01_revoked.bak" "$F_PSTATE"
chmod 600 "$F_PSTATE"

# F01.4: Malformed/incomplete/contradictory schema-v2 principal-state.json rejected with zero mutations AND --replace-certs + --import-dir preserve state
f01_4_ok=true
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); d["schema_version"]=1; json.dump(d,open(sys.argv[1],"w"))' "$F_PSTATE"
chmod 600 "$F_PSTATE"
: > "$F_LOG"
KIQ_DOCKER_BIN="${F_DIR}/docker" KIQ_STATE_DIR="$F_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --apply >/dev/null 2>&1 && f01_4_ok=false
[ "$(grep -cE "(--alter|--add|--remove)" "$F_LOG" || true)" -eq 0 ] || f01_4_ok=false

cp "${TMP_BASE}/f01_revoked.bak" "$F_PSTATE"
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); del d["managed_principals_history"]; json.dump(d,open(sys.argv[1],"w"))' "$F_PSTATE"
chmod 600 "$F_PSTATE"
KIQ_DOCKER_BIN="${F_DIR}/docker" KIQ_STATE_DIR="$F_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --apply >/dev/null 2>&1 && f01_4_ok=false

cp "${TMP_BASE}/f01_revoked.bak" "$F_PSTATE"
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); d["principals"]["app-a-producer"]["status"]="ACTIVE"; json.dump(d,open(sys.argv[1],"w"))' "$F_PSTATE"
chmod 600 "$F_PSTATE"
KIQ_DOCKER_BIN="${F_DIR}/docker" KIQ_STATE_DIR="$F_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --apply >/dev/null 2>&1 && f01_4_ok=false

cp "${TMP_BASE}/f01_revoked.bak" "$F_PSTATE"
chmod 600 "$F_PSTATE"
REV_SNAP="$(cat "$F_PSTATE")"
MOCK_NO_CONTAINERS=true KIQ_DOCKER_BIN="${F_DIR}/docker" KIQ_STATE_DIR="$F_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/security-bootstrap.sh" --replace-certs >/dev/null 2>&1 || f01_4_ok=false
[ "$(cat "$F_PSTATE")" = "$REV_SNAP" ] || f01_4_ok=false
F01_IMP="${TMP_BASE}/f01_import_ca"
mkdir -p -m 0700 "$F01_IMP"
openssl req -x509 -newkey rsa:2048 -nodes -keyout "${F01_IMP}/ca.key" -out "${F01_IMP}/ca.crt" \
    -days 90 -subj "/O=KIQ/OU=import/CN=kiq-imported-ca" \
    -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" >/dev/null 2>&1
chmod 600 "${F01_IMP}/ca.key" "${F01_IMP}/ca.crt"
MOCK_NO_CONTAINERS=true KIQ_DOCKER_BIN="${F_DIR}/docker" KIQ_STATE_DIR="$F_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/security-bootstrap.sh" --import-dir "$F01_IMP" >/dev/null 2>&1 || f01_4_ok=false
[ "$(cat "$F_PSTATE")" = "$REV_SNAP" ] || f01_4_ok=false
if [ "$f01_4_ok" = "true" ]; then
    pass_test "PR3F3_F01_4" "Malformed, incomplete, and contradictory principal-state.json rejected with zero mutations; --replace-certs and --import-dir preserve state"
else
    fail_test "PR3F3_F01_4" "Schema-v2 validation or state preservation across cert replace/import failed"
fi

# F01.5: Repeated normal --apply with valid schema-v2 principal-state.json is idempotent (0 mutations) and preserves revoked principal
: > "$F_LOG"
f01_5_ok=true
KIQ_DOCKER_BIN="${F_DIR}/docker" KIQ_STATE_DIR="$F_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --apply >/dev/null 2>&1 || f01_5_ok=false
[ "$(grep -cE "(--alter|--add|--remove)" "$F_LOG" || true)" -eq 0 ] || f01_5_ok=false
! grep -qx "app-a-producer" "${F_KAFKA}/users.txt" || f01_5_ok=false
KIQ_DOCKER_BIN="${F_DIR}/docker" KIQ_STATE_DIR="$F_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --verify >/dev/null 2>&1 || f01_5_ok=false
if [ "$f01_5_ok" = "true" ]; then
    pass_test "PR3F3_F01_5" "Repeated normal --apply with valid state executes zero mutations and preserves revoked principal"
else
    fail_test "PR3F3_F01_5" "Repeated normal --apply failed idempotency or verification"
fi

# ==============================================================================
# F02 — Interrupted Re-enrollment Actual Access State (5 cases)
# ==============================================================================

# F02.1: Failure immediately after SCRAM creation -> compensating cleanup deletes SCRAM from mocked Kafka
printf "0\n" > "${F_KAFKA}/add_acl_count.txt"
f02_1_rc=0; f02_1_out=""
f02_1_out="$(MOCK_FAIL_ON_ADD_N=1 KIQ_DOCKER_BIN="${F_DIR}/docker" KIQ_STATE_DIR="$F_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --reenroll-user app-a-producer --confirm-reenroll app-a-producer 2>&1)" || f02_1_rc=$?
if [ "$f02_1_rc" -ne 0 ] && \
   ! grep -qx "app-a-producer" "${F_KAFKA}/users.txt" && \
   ! grep -q "^User:app-a-producer|" "${F_KAFKA}/acls.txt" && \
   python3 -c '
import json, sys
r = json.load(open(sys.argv[1]))["principals"]["app-a-producer"]
assert r["status"] == "REENROLLMENT_PENDING"
assert r["kafka_access_state"] == "COMPENSATED_REVOKED"
' "$F_PSTATE" && \
   printf "%s" "$f02_1_out" | grep -q "COMPENSATION_SUCCEEDED"; then
    pass_test "PR3F3_F02_1" "Re-enrollment failure after SCRAM creation compensates by removing SCRAM credential in Kafka (COMPENSATED_REVOKED)"
else
    fail_test "PR3F3_F02_1" "Post-SCRAM re-enrollment compensation failed (rc=${f02_1_rc})"
fi

# F02.2: Failure after partial ACL creation -> compensating cleanup removes BOTH partial ACL AND SCRAM from mocked Kafka
printf "0\n" > "${F_KAFKA}/add_acl_count.txt"
f02_2_rc=0
MOCK_FAIL_ON_ADD_N=2 KIQ_DOCKER_BIN="${F_DIR}/docker" KIQ_STATE_DIR="$F_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --reenroll-user app-a-producer --confirm-reenroll app-a-producer >/dev/null 2>&1 || f02_2_rc=$?
if [ "$f02_2_rc" -ne 0 ] && \
   ! grep -qx "app-a-producer" "${F_KAFKA}/users.txt" && \
   ! grep -q "^User:app-a-producer|" "${F_KAFKA}/acls.txt" && \
   python3 -c '
import json, sys
r = json.load(open(sys.argv[1]))["principals"]["app-a-producer"]
assert r["status"] == "REENROLLMENT_PENDING"
assert r["kafka_access_state"] == "COMPENSATED_REVOKED"
' "$F_PSTATE"; then
    pass_test "PR3F3_F02_2" "Re-enrollment failure after partial ACL creation removes partial ACL and SCRAM credential from Kafka"
else
    fail_test "PR3F3_F02_2" "Partial-ACL re-enrollment compensation left residual Kafka access (rc=${f02_2_rc})"
fi

# F02.3: Failure after ALL ACLs installed & verified but BEFORE ACTIVE persistence -> compensating cleanup removes ALL ACLs & SCRAM
rm -f "${F_KAFKA}/list_count.txt"
f02_3_rc=0; f02_3_out=""
f02_3_out="$(MOCK_CHMOD_RO_ON_LIST_COUNT=2 MOCK_CHMOD_RO_TARGET="${F_SEC}/credentials" \
    KIQ_DOCKER_BIN="${F_DIR}/docker" KIQ_STATE_DIR="$F_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --reenroll-user app-a-producer --confirm-reenroll app-a-producer 2>&1)" || f02_3_rc=$?
chmod 700 "${F_SEC}/credentials"
rm -f "${F_KAFKA}/list_count.txt"
if [ "$f02_3_rc" -ne 0 ] && \
   ! grep -qx "app-a-producer" "${F_KAFKA}/users.txt" && \
   ! grep -q "^User:app-a-producer|" "${F_KAFKA}/acls.txt" && \
   python3 -c 'import json,sys; assert json.load(open(sys.argv[1]))["principals"]["app-a-producer"]["status"] == "REENROLLMENT_PENDING"' "$F_PSTATE" && \
   printf "%s" "$f02_3_out" | grep -q "persist_active_state"; then
    pass_test "PR3F3_F02_3" "Failure before ACTIVE persistence triggers compensating removal of all installed ACLs and SCRAM from Kafka"
else
    fail_test "PR3F3_F02_3" "Pre-ACTIVE persistence failure left active Kafka access behind (rc=${f02_3_rc})"
fi

# F02.4: Uncompensated failure preserves RESIDUAL_ACCESS_POSSIBLE evidence and guarded --revoke-user reconciles residual Kafka access cleanly
printf "0\n" > "${F_KAFKA}/add_acl_count.txt"
f02_4_res_rc=0; f02_4_res_out=""
f02_4_res_out="$(MOCK_FAIL_ON_ADD_N=2 MOCK_ACL_REM_FAIL=true MOCK_SCRAM_DEL_FAIL=true \
    KIQ_DOCKER_BIN="${F_DIR}/docker" KIQ_STATE_DIR="$F_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --reenroll-user app-a-producer --confirm-reenroll app-a-producer 2>&1)" || f02_4_res_rc=$?
f02_4_ok=true
[ "$f02_4_res_rc" -ne 0 ] || f02_4_ok=false
grep -qx "app-a-producer" "${F_KAFKA}/users.txt" || f02_4_ok=false
grep -q "^User:app-a-producer|" "${F_KAFKA}/acls.txt" || f02_4_ok=false
printf "%s" "$f02_4_res_out" | grep -q "RESIDUAL_ACCESS_POSSIBLE" || f02_4_ok=false
python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["principals"]["app-a-producer"]; assert r["status"]=="REENROLLMENT_PENDING" and r["kafka_access_state"]=="RESIDUAL_ACCESS_POSSIBLE"' "$F_PSTATE" || f02_4_ok=false
KIQ_DOCKER_BIN="${F_DIR}/docker" KIQ_STATE_DIR="$F_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --revoke-user app-a-producer >/dev/null 2>&1 || f02_4_ok=false
! grep -qx "app-a-producer" "${F_KAFKA}/users.txt" || f02_4_ok=false
! grep -q "^User:app-a-producer|" "${F_KAFKA}/acls.txt" || f02_4_ok=false
python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["principals"]["app-a-producer"]; assert r["status"]=="REVOKED" and r["kafka_access_state"]=="VERIFIED_REVOKED"' "$F_PSTATE" || f02_4_ok=false
if [ "$f02_4_ok" = "true" ]; then
    pass_test "PR3F3_F02_4" "Uncompensated residual Kafka access recorded as RESIDUAL_ACCESS_POSSIBLE and cleanly reconciled by guarded --revoke-user"
else
    fail_test "PR3F3_F02_4" "Residual access evidence or guarded revocation recovery failed"
fi

# F02.5: Successful explicit re-enrollment reconciles stale residual ACLs, installs fresh SCRAM/ACLs, sets VERIFIED_ACTIVE, and passes --verify
printf "0\n" > "${F_KAFKA}/add_acl_count.txt"
MOCK_FAIL_ON_ADD_N=1 MOCK_SCRAM_DEL_FAIL=true KIQ_DOCKER_BIN="${F_DIR}/docker" KIQ_STATE_DIR="$F_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --reenroll-user app-a-producer --confirm-reenroll app-a-producer >/dev/null 2>&1 || true
printf "User:app-a-producer|TOPIC|stale.|PREFIXED|DELETE|*|ALLOW\n" >> "${F_KAFKA}/acls.txt"
f02_5_ok=true
KIQ_DOCKER_BIN="${F_DIR}/docker" KIQ_STATE_DIR="$F_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --reenroll-user app-a-producer --confirm-reenroll app-a-producer >/dev/null 2>&1 || f02_5_ok=false
grep -qx "app-a-producer" "${F_KAFKA}/users.txt" || f02_5_ok=false
! grep -q "|stale\.|" "${F_KAFKA}/acls.txt" || f02_5_ok=false
grep -q "^User:app-a-producer|TOPIC|app-a\.|PREFIXED|WRITE|" "${F_KAFKA}/acls.txt" || f02_5_ok=false
python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["principals"]["app-a-producer"]; assert r["status"]=="ACTIVE" and r["kafka_access_state"]=="VERIFIED_ACTIVE"' "$F_PSTATE" || f02_5_ok=false
KIQ_DOCKER_BIN="${F_DIR}/docker" KIQ_STATE_DIR="$F_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --verify >/dev/null 2>&1 || f02_5_ok=false
if [ "$f02_5_ok" = "true" ]; then
    pass_test "PR3F3_F02_5" "Guarded explicit re-enrollment reconciles stale residual ACLs, installs fresh SCRAM/ACLs, sets VERIFIED_ACTIVE, and passes --verify"
else
    fail_test "PR3F3_F02_5" "Successful explicit re-enrollment verification failed"
fi

# ==============================================================================
# F03 — Complete Mounted Secret Validation Coverage (5 cases)
# ==============================================================================
F03_HOOK="${TMP_BASE}/f03_6node_hook.sh"
F03_NODES_LOG="${TMP_BASE}/f03_nodes.log"
cat > "$F03_HOOK" <<'EOF'
#!/usr/bin/env bash
node="$1" node_dir="$2" req_files="$3"
printf "%s\n" "$node" >> "${F03_NODES_LOG}"
if [ "${MOCK_FAIL_NODE:-}" = "$node" ]; then
    echo "UNREADABLE_SECRET:kafka.keystore.p12 on ${node} (container_uid_gid=1000:1000)" >&2
    exit 1
fi
for f in $req_files; do
    [ -f "${node_dir}/${f}" ] && [ -r "${node_dir}/${f}" ] && [ -s "${node_dir}/${f}" ] || exit 1
done
exit 0
EOF
chmod +x "$F03_HOOK"

# F03.1: Unreadable secret on kafka-controller-2 AND kafka-3 BOTH detected across 6-node check
f03_1_c2=0; f03_1_b3=0
F03_NODES_LOG="$F03_NODES_LOG" MOCK_FAIL_NODE="kafka-controller-2" KIQ_SEC_CONTAINER_ACCESS_CMD="$F03_HOOK" bash -c '
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; . "'"${REPO_ROOT}"'/scripts/lib/security.sh"
    kiq_sec_verify_container_secret_access "'"${F_SEC}"'"
' >/dev/null 2>&1 || f03_1_c2=$?
F03_NODES_LOG="$F03_NODES_LOG" MOCK_FAIL_NODE="kafka-3" KIQ_SEC_CONTAINER_ACCESS_CMD="$F03_HOOK" bash -c '
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; . "'"${REPO_ROOT}"'/scripts/lib/security.sh"
    kiq_sec_verify_container_secret_access "'"${F_SEC}"'"
' >/dev/null 2>&1 || f03_1_b3=$?
if [ "$f03_1_c2" -eq 1 ] && [ "$f03_1_b3" -eq 1 ]; then
    pass_test "PR3F3_F03_1" "Container secret validation checks all 6 nodes and catches unreadable secrets on kafka-controller-2 and kafka-3"
else
    fail_test "PR3F3_F03_1" "Failed to catch unreadable secret on controller-2 or broker-3 (c2=${f03_1_c2}, b3=${f03_1_b3})"
fi

# F03.2: Unexpected rogue CA injected into per-principal client truststore rejected fail-closed
openssl req -x509 -newkey rsa:2048 -nodes -keyout "${TMP_BASE}/rogue_ca.key" -out "${TMP_BASE}/rogue_ca.crt" \
    -days 30 -subj "/CN=unexpected-rogue-ca" -addext "basicConstraints=critical,CA:TRUE" >/dev/null 2>&1
F03_P_TS="${F_SEC}/clients/by-principal/app-a-producer/truststore.p12"
cp "$F03_P_TS" "${TMP_BASE}/f03_pts.bak"
spw_f03="$(cat "${F_SEC}/credentials/store.pass")"
printf "%s\n" "$spw_f03" | keytool -importcert -noprompt -alias rogue-princ-ca \
    -file "${TMP_BASE}/rogue_ca.crt" -keystore "$F03_P_TS" -storetype PKCS12 >/dev/null 2>&1
chmod 600 "$F03_P_TS"
f03_2_err=""
if ! f03_2_err="$(KIQ_DOCKER_BIN="${F_DIR}/docker" KIQ_STATE_DIR="$F_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/security-bootstrap.sh" --validate 2>&1)" && \
   printf "%s" "$f03_2_err" | grep -q "unexpected unauthorized trust anchor"; then
    pass_test "PR3F3_F03_2" "Unexpected rogue CA inside per-principal client truststore (app-a-producer) rejected fail-closed"
else
    fail_test "PR3F3_F03_2" "Unexpected CA in per-principal truststore was accepted"
fi
cp "${TMP_BASE}/f03_pts.bak" "$F03_P_TS"
chmod 600 "$F03_P_TS"

# F03.3: Missing per-principal client truststore rejected fail-closed
F03_MISS_TS="${F_SEC}/clients/by-principal/app-b-consumer/truststore.p12"
mv "$F03_MISS_TS" "${TMP_BASE}/f03_miss_ts.bak"
f03_3_rc=0
KIQ_DOCKER_BIN="${F_DIR}/docker" KIQ_STATE_DIR="$F_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/security-bootstrap.sh" --validate >/dev/null 2>&1 || f03_3_rc=$?
mv "${TMP_BASE}/f03_miss_ts.bak" "$F03_MISS_TS"
if [ "$f03_3_rc" -ne 0 ]; then
    pass_test "PR3F3_F03_3" "Missing per-principal client truststore (app-b-consumer) rejected fail-closed"
else
    fail_test "PR3F3_F03_3" "Missing per-principal client truststore was accepted"
fi

# F03.4: Valid complete six-node secret inventory + all per-principal truststores pass & keep strict private host permissions
: > "$F03_NODES_LOG"
f03_4_out=""
f03_4_ok=true
KIQ_DOCKER_BIN="${F_DIR}/docker" KIQ_STATE_DIR="$F_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/security-bootstrap.sh" --validate >/dev/null 2>&1 || f03_4_ok=false
f03_4_out="$(F03_NODES_LOG="$F03_NODES_LOG" KIQ_SEC_CONTAINER_ACCESS_CMD="$F03_HOOK" bash -c '
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; . "'"${REPO_ROOT}"'/scripts/lib/security.sh"
    kiq_sec_verify_container_secret_access "'"${F_SEC}"'"
' 2>&1)" || f03_4_ok=false
checked_n="$(sort -u "$F03_NODES_LOG" | wc -l | tr -d ' ')"
[ "$checked_n" -eq 6 ] || f03_4_ok=false
python3 -c '
import os, stat, sys
for root, dirs, files in os.walk(sys.argv[1]):
    for p in [root] + [os.path.join(root, x) for x in dirs + files]:
        mode = stat.S_IMODE(os.lstat(p).st_mode)
        assert (mode & 0o027) == 0, f"Unsafe mode {oct(mode)} on {p}"
' "$F_SEC" || f03_4_ok=false
if [ "$f03_4_ok" = "true" ]; then
    pass_test "PR3F3_F03_4" "Complete 6-node secret inventory and all per-principal truststores pass validation with strict private host permissions"
else
    fail_test "PR3F3_F03_4" "6-node inventory validation or private permission check failed (checked=${checked_n})"
fi

# F03.5: Mock hook output tagged NOT_LIVE_RUNTIME AND preflight.sh rejects test hook as qualification PASS (keeps UNKNOWN/BLOCKED)
f03_5_ok=true
printf "%s" "$f03_4_out" | grep -q "EVIDENCE_SOURCE=MOCK_TEST_HOOK (NOT_LIVE_RUNTIME)" || f03_5_ok=false
f03_5_pf_hook="$(F03_NODES_LOG="$F03_NODES_LOG" KIQ_SEC_CONTAINER_ACCESS_CMD="$F03_HOOK" \
    PREFLIGHT_ALLOW_UNVERIFIED_STORAGE=true PREFLIGHT_SKIP_HOST_PORT_BIND_TEST=true \
    KIQ_DOCKER_BIN="${F_DIR}/docker" KIQ_STATE_DIR="$F_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/preflight.sh" --json --core-only 2>/dev/null || true)"
python3 -c '
import json, sys
d = json.loads(sys.argv[1])
chk = {c["id"]: c for c in d["checks"]}.get("container_secret_access")
assert chk is not None, "container_secret_access missing from preflight"
assert chk["status"] == "UNKNOWN", f"Expected UNKNOWN for rejected mock hook, got {chk}"
assert "mock_test_hook_rejected" in chk["detail"]
' "$f03_5_pf_hook" || f03_5_ok=false
f03_5_pf_blk="$(PREFLIGHT_ALLOW_UNVERIFIED_STORAGE=true PREFLIGHT_SKIP_HOST_PORT_BIND_TEST=true \
    KIQ_DOCKER_BIN="${F_DIR}/docker" KIQ_STATE_DIR="$F_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/preflight.sh" --json --core-only 2>/dev/null || true)"
python3 -c '
import json, sys
d = json.loads(sys.argv[1])
chk = {c["id"]: c for c in d["checks"]}.get("container_secret_access")
assert chk is not None, "container_secret_access missing from preflight"
assert chk["status"] == "UNKNOWN", f"Expected UNKNOWN for uncached image, got {chk}"
assert "live_runtime_blocked" in chk["detail"]
' "$f03_5_pf_blk" || f03_5_ok=false
if [ "$f03_5_ok" = "true" ]; then
    pass_test "PR3F3_F03_5" "Mock access hook tagged NOT_LIVE_RUNTIME and rejected by preflight.sh qualification (never produces live PASS); uncached image remains BLOCKED/UNKNOWN"
else
    fail_test "PR3F3_F03_5" "Mock hook evidence distinction or preflight qualification guard failed"
fi

printf "\nKIQ-PR03 Final Security Boundary Closure Summary: passed=%d failed=%d\n" "$PASS_COUNT" "$FAIL_COUNT"
if [ "$FAIL_COUNT" -gt 0 ]; then
    exit 1
fi
exit 0
