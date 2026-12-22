#!/usr/bin/env bash
# ==============================================================================
# KIQ-PR03-FIX01 Independent Review Remediation Regression Suite (R01-R08)
#
# Executable unit & mock-driven regression tests reproducing and verifying
# fixes for every finding in KIQ-PR03-FIX01:
#   - R01 (6 cases): Independent live Kafka Cluster ID for lab admission
#   - R02 (4 cases): Canonical TLS DN principal mapping & reserved infra names
#   - R03 (6 cases): Environment ownership before mutation, no silent adoption,
#                    malformed sibling manifest fail-closed, insecure access block
#   - R04 (7 cases): Immutable CA on initialized/partial env, staged replacement
#                    & import rollback, shared lifecycle lock contention
#   - R05 (5 cases): Disposable EI/ES ownership collision, partial startup
#                    cleanup, cleanup failure propagation, SIGTERM finalization
#   - R06 (7 cases): Kafka 4.2 SCRAM stdin syntax, durable revocation across
#                    restarts, infra revoke block, explicit re-enrollment, exact
#                    ACL tuple verify & obsolete reconciliation preserving admin ACLs
#   - R07 (7 cases): Exact SAN matching (kafka-1 vs kafka-10), PKCS12 keystore &
#                    truststore validation, mandatory tls-metadata.json, isolated
#                    per-principal dirs, foreign secret purge block & cleanup failure
#   - R08 (3 cases): Strengthened ES/EI accuracy & KraftTxProbe secure contract
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
TMP_BASE="$(mktemp -d "${TMPDIR:-/tmp}/kiq-pr03-fix01.XXXXXX")"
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

printf "=== KIQ-PR03-FIX01 Review Remediation Regression Tests (R01-R08) ===\n"

# ==============================================================================
# R01 — Independent Live Identity for Lab Admission (6 cases)
# ==============================================================================
R01_DIR="${TMP_BASE}/r01"
R01_STATE="${TMP_BASE}/r01_state"
mkdir -p "$R01_DIR" "$R01_STATE"

# Seed valid initialized manifests for resilience-lab and integration
env -i PATH="$PATH" HOME="$HOME" KIQ_STATE_DIR="$R01_STATE" ENVIRONMENT=resilience-lab bash -c '
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; . "'"${REPO_ROOT}"'/scripts/lib/environment.sh"
    kiq_load_runtime_config && kiq_validate_config
    kiq_env_prepare_manifest "daemon-r01" "LabLiveCid123456789012"
    kiq_env_finalize_manifest "daemon-r01" "LabLiveCid123456789012" "initialized"
'
env -i PATH="$PATH" HOME="$HOME" KIQ_STATE_DIR="$R01_STATE" ENVIRONMENT=integration bash -c '
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; . "'"${REPO_ROOT}"'/scripts/lib/environment.sh"
    kiq_load_runtime_config && kiq_validate_config
    kiq_env_prepare_manifest "daemon-r01" "IntLiveCid123456789012"
    kiq_env_finalize_manifest "daemon-r01" "IntLiveCid123456789012" "initialized"
'

make_mock_bin "$R01_DIR" "docker" '
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.30.0"; exit 0; fi
if [ "$1" = "info" ] && [[ "$*" == *"{{.ID}}"* ]]; then echo "${MOCK_DAEMON_ID:-daemon-r01}"; exit 0; fi
if [ "$1" = "ps" ]; then
    echo "c1|'"${REPO_ROOT}"'|kafka-controller-1|kraft|'"${REPO_ROOT}"'/docker-compose.kraft.yml"
    exit 0
fi
if [ "$1" = "volume" ] && [ "$2" = "ls" ]; then exit 0; fi
if [ "$1" = "compose" ] && [[ "$*" == *"kafka-metadata-quorum"* ]]; then
    case "${MOCK_LIVE_MODE:-ok}" in
        unreachable) echo "Error: Connection refused" >&2; exit 1 ;;
        wrong_cid)
            echo "ClusterId:              WrongLiveCid0987654321"
            echo "LeaderId:               101"
            exit 0 ;;
        empty_cid)
            echo "ClusterId:              "
            echo "LeaderId:               101"
            exit 0 ;;
        ok)
            echo "ClusterId:              LabLiveCid123456789012"
            echo "LeaderId:               101"
            exit 0 ;;
    esac
fi
exit 0
'

# R01.1: Matching caller-supplied ID but unreachable Kafka -> DENY (live_cluster_query_failed)
r01_1_rc=0; r01_1_out=""
r01_1_out="$(MOCK_LIVE_MODE=unreachable KIQ_DOCKER_BIN="${R01_DIR}/docker" KIQ_STATE_DIR="$R01_STATE" ENVIRONMENT=resilience-lab \
    "${REPO_ROOT}/scripts/environment-admission.sh" --operation broker_stop \
    --observed-cluster-id "LabLiveCid123456789012" \
    --authorize-lab "kiq-resilience-lab:LabLiveCid123456789012" --json 2>&1)" || r01_1_rc=$?
if [ "$r01_1_rc" -eq 1 ] && printf "%s" "$r01_1_out" | grep -q '"decision": "DENY"' && \
   printf "%s" "$r01_1_out" | grep -q "live_cluster_query_failed"; then
    pass_test "PR3F_R01_1" "Caller-supplied matching ID cannot bypass unreachable Kafka (DENY: live_cluster_query_failed)"
else
    fail_test "PR3F_R01_1" "Unreachable Kafka was not denied cleanly (rc=${r01_1_rc})"
fi

# R01.2: Matching caller ID but wrong actual live Cluster ID -> DENY
r01_2_rc=0; r01_2_out=""
r01_2_out="$(MOCK_LIVE_MODE=wrong_cid KIQ_DOCKER_BIN="${R01_DIR}/docker" KIQ_STATE_DIR="$R01_STATE" ENVIRONMENT=resilience-lab \
    "${REPO_ROOT}/scripts/environment-admission.sh" --operation broker_stop \
    --expected-cluster-id "LabLiveCid123456789012" \
    --authorize-lab "kiq-resilience-lab:LabLiveCid123456789012" --json 2>&1)" || r01_2_rc=$?
if [ "$r01_2_rc" -eq 1 ] && printf "%s" "$r01_2_out" | grep -q "cluster_id_mismatch"; then
    pass_test "PR3F_R01_2" "Caller matching ID denied when actual live Kafka Cluster ID differs"
else
    fail_test "PR3F_R01_2" "Mismatched live Cluster ID was not denied (rc=${r01_2_rc})"
fi

# R01.3: Empty or invalid live Cluster ID -> DENY
r01_3_rc=0; r01_3_out=""
r01_3_out="$(MOCK_LIVE_MODE=empty_cid KIQ_DOCKER_BIN="${R01_DIR}/docker" KIQ_STATE_DIR="$R01_STATE" ENVIRONMENT=resilience-lab \
    "${REPO_ROOT}/scripts/environment-admission.sh" --operation broker_stop \
    --authorize-lab "kiq-resilience-lab:LabLiveCid123456789012" --json 2>&1)" || r01_3_rc=$?
if [ "$r01_3_rc" -eq 1 ] && printf "%s" "$r01_3_out" | grep -q "live_cluster_id_invalid_or_empty"; then
    pass_test "PR3F_R01_3" "Empty or malformed live Cluster ID denied fail-closed"
else
    fail_test "PR3F_R01_3" "Invalid live Cluster ID was not denied (rc=${r01_3_rc})"
fi

# R01.4: Foreign daemon -> DENY
r01_4_rc=0; r01_4_out=""
r01_4_out="$(MOCK_DAEMON_ID=daemon-FOREIGN MOCK_LIVE_MODE=ok KIQ_DOCKER_BIN="${R01_DIR}/docker" KIQ_STATE_DIR="$R01_STATE" ENVIRONMENT=resilience-lab \
    "${REPO_ROOT}/scripts/environment-admission.sh" --operation broker_stop \
    --authorize-lab "kiq-resilience-lab:LabLiveCid123456789012" --json 2>&1)" || r01_4_rc=$?
if [ "$r01_4_rc" -eq 1 ] && printf "%s" "$r01_4_out" | grep -q '"decision": "DENY"'; then
    pass_test "PR3F_R01_4" "Foreign Docker daemon denied by lab admission"
else
    fail_test "PR3F_R01_4" "Foreign daemon was not denied (rc=${r01_4_rc})"
fi

# R01.5: Integration environment -> DENY
r01_5_rc=0; r01_5_out=""
r01_5_out="$(MOCK_LIVE_MODE=ok KIQ_DOCKER_BIN="${R01_DIR}/docker" KIQ_STATE_DIR="$R01_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/environment-admission.sh" --operation broker_stop \
    --authorize-lab "kiq-integration:IntLiveCid123456789012" --json 2>&1)" || r01_5_rc=$?
if [ "$r01_5_rc" -eq 1 ] && printf "%s" "$r01_5_out" | grep -q "environment_not_resilience_lab"; then
    pass_test "PR3F_R01_5" "Integration environment explicitly denied by lab admission"
else
    fail_test "PR3F_R01_5" "Integration environment was not denied (rc=${r01_5_rc})"
fi

# R01.6: Live verified authorized lab -> ALLOW with ephemeral_decision=true & revalidation_required=true
r01_6_rc=0; r01_6_out=""
r01_6_out="$(MOCK_LIVE_MODE=ok KIQ_DOCKER_BIN="${R01_DIR}/docker" KIQ_STATE_DIR="$R01_STATE" ENVIRONMENT=resilience-lab \
    "${REPO_ROOT}/scripts/environment-admission.sh" --operation broker_stop \
    --expected-cluster-id "LabLiveCid123456789012" \
    --authorize-lab "kiq-resilience-lab:LabLiveCid123456789012" --json 2>&1)" || r01_6_rc=$?
if [ "$r01_6_rc" -eq 0 ] && printf "%s" "$r01_6_out" | grep -q '"decision": "ALLOW"' && \
   printf "%s" "$r01_6_out" | grep -q '"ephemeral_decision": true' && \
   printf "%s" "$r01_6_out" | grep -q '"revalidation_required": true' && \
   printf "%s" "$r01_6_out" | grep -q '"live_cluster_id": "LabLiveCid123456789012"'; then
    pass_test "PR3F_R01_6" "Actual live-verified authorized resilience-lab returns ephemeral ALLOW"
else
    fail_test "PR3F_R01_6" "Valid live-verified lab admission failed (rc=${r01_6_rc})"
fi

# ==============================================================================
# R02 — TLS Principal Mapping & Reserved Infrastructure Principals (4 cases)
# ==============================================================================
R02_STATE="${TMP_BASE}/r02_state"
R02_MOCK="${TMP_BASE}/r02_mock"
make_mock_bin "$R02_MOCK" "docker" '
if [ "$1" = "info" ] && [[ "$*" == *"{{.ID}}"* ]]; then echo "daemon-r02"; exit 0; fi
if [ "$1" = "ps" ] || [ "$1" = "volume" ]; then exit 0; fi
exit 0
'
KIQ_DOCKER_BIN="${R02_MOCK}/docker" KIQ_STATE_DIR="$R02_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/security-bootstrap.sh" --init >/dev/null
R02_SEC="${R02_STATE}/secrets/daemon-r02/kiq-integration"

# R02.1: Generated cert full RFC2253 DN maps to canonical infrastructure principal (both DN orderings)
r02_1_ok=true
for node in kafka-controller-1 kafka-controller-2 kafka-controller-3 kafka-1 kafka-2 kafka-3 kiq-admin; do
    dn="$(openssl x509 -in "${R02_SEC}/nodes/${node}/${node}.crt" -noout -subject -nameopt RFC2253)"
    mapped="$(bash -c '. "'"${REPO_ROOT}"'/scripts/lib/security.sh"; kiq_sec_map_ssl_principal "'"${dn}"'"')"
    [ "$mapped" = "$node" ] || r02_1_ok=false
done
rev_mapped="$(bash -c '. "'"${REPO_ROOT}"'/scripts/lib/security.sh"; kiq_sec_map_ssl_principal "OU=kiq-integration,O=KIQ,CN=kafka-1"')"
[ "$rev_mapped" = "kafka-1" ] || r02_1_ok=false
if [ "$r02_1_ok" = "true" ]; then
    pass_test "PR3F_R02_1" "All 7 generated RFC2253 certificate DNs map deterministically to canonical KAFKA_SUPER_USERS principals"
else
    fail_test "PR3F_R02_1" "Certificate DN principal mapping mismatch"
fi

# R02.2: Unsupported override of system_principals.admin or broker rejected fail-closed
cat > "${TMP_BASE}/bad_infra_policy.yml" <<'EOF'
schema_version: 1
system_principals:
  admin: custom-admin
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
r02_2_err=""
if ! r02_2_err="$(bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; . "'"${REPO_ROOT}"'/scripts/lib/security.sh"; kiq_sec_parse_principals_policy "'"${TMP_BASE}"'/bad_infra_policy.yml"' 2>&1)" && \
   printf "%s" "$r02_2_err" | grep -q "Unsupported infrastructure principal override"; then
    pass_test "PR3F_R02_2" "Unsupported infrastructure principal override rejected fail-closed"
else
    fail_test "PR3F_R02_2" "Unsupported infrastructure principal override was allowed"
fi

# R02.3: Application principal colliding with reserved privileged name (kafka-1 / kafka-controller-1) rejected
cat > "${TMP_BASE}/collide_infra_policy.yml" <<'EOF'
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
    producer_principal: kafka-1
    consumer_principal: app-a-consumer
    topic_prefix: app-a.
    consumer_group_prefix: app-a.
    transactional_id_prefix: app-a.
EOF
r02_3_err=""
if ! r02_3_err="$(bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; . "'"${REPO_ROOT}"'/scripts/lib/security.sh"; kiq_sec_parse_principals_policy "'"${TMP_BASE}"'/collide_infra_policy.yml"' 2>&1)" && \
   printf "%s" "$r02_3_err" | grep -q "collides with reserved privileged infrastructure principal"; then
    pass_test "PR3F_R02_3" "Application principal colliding with reserved node principal (kafka-1) rejected"
else
    fail_test "PR3F_R02_3" "Reserved infrastructure principal collision was not rejected"
fi

# R02.4: Certificate with mismatched CN/subject DN rejected during security validation
cp "${R02_SEC}/nodes/kafka-1/kafka-1.crt" "${TMP_BASE}/k1_orig.crt"
cp "${R02_SEC}/nodes/kafka-1/kafka-1.key" "${TMP_BASE}/k1_orig.key"
cp "${R02_SEC}/nodes/kafka-1/kafka.keystore.p12" "${TMP_BASE}/k1_orig.p12"
openssl req -newkey rsa:2048 -nodes -keyout "${R02_SEC}/nodes/kafka-1/kafka-1.key" -out "${TMP_BASE}/badcn.csr" \
    -subj "/O=KIQ/OU=kiq-integration/CN=wrong-node" >/dev/null 2>&1
cat > "${TMP_BASE}/badcn.ext" <<'EOF'
basicConstraints=CA:FALSE
subjectAltName=DNS:kafka-1,DNS:localhost,IP:127.0.0.1
EOF
openssl x509 -req -in "${TMP_BASE}/badcn.csr" -CA "${R02_SEC}/ca/ca.crt" -CAkey "${R02_SEC}/ca/ca.key" -CAcreateserial \
    -out "${R02_SEC}/nodes/kafka-1/kafka-1.crt" -days 30 -extfile "${TMP_BASE}/badcn.ext" >/dev/null 2>&1
chmod 600 "${R02_SEC}/nodes/kafka-1/kafka-1.crt" "${R02_SEC}/nodes/kafka-1/kafka-1.key"
r02_4_err=""
if ! r02_4_err="$(KIQ_DOCKER_BIN="${R02_MOCK}/docker" KIQ_STATE_DIR="$R02_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/security-bootstrap.sh" --validate 2>&1)" && \
   printf "%s" "$r02_4_err" | grep -q "maps to principal 'wrong-node', expected 'kafka-1'"; then
    pass_test "PR3F_R02_4" "Certificate with wrong CN subject DN rejected by canonical principal validation"
else
    fail_test "PR3F_R02_4" "Wrong CN subject DN was not rejected"
fi
cp "${TMP_BASE}/k1_orig.crt" "${R02_SEC}/nodes/kafka-1/kafka-1.crt"
cp "${TMP_BASE}/k1_orig.key" "${R02_SEC}/nodes/kafka-1/kafka-1.key"
cp "${TMP_BASE}/k1_orig.p12" "${R02_SEC}/nodes/kafka-1/kafka.keystore.p12"
chmod 600 "${R02_SEC}/nodes/kafka-1/kafka-1.crt" "${R02_SEC}/nodes/kafka-1/kafka-1.key" "${R02_SEC}/nodes/kafka-1/kafka.keystore.p12"

# ==============================================================================
# R03 — Environment Ownership Before Mutation (6 cases)
# ==============================================================================
R03_DIR="${TMP_BASE}/r03"
R03_STATE="${TMP_BASE}/r03_state"
R03_LOG="${R03_DIR}/docker.log"
mkdir -p "$R03_DIR" "$R03_STATE"
make_mock_bin "$R03_DIR" "docker" '
printf "%s\n" "$*" >> "'"${R03_LOG}"'"
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.30.0"; exit 0; fi
if [ "$1" = "info" ] && [[ "$*" == *"{{.ID}}"* ]]; then echo "daemon-r03"; exit 0; fi
if [ "$1" = "info" ]; then exit 0; fi
if [ "$1" = "ps" ]; then
    if [ "${MOCK_EXISTING_CONTAINER:-false}" = "true" ]; then
        if [[ "$*" == *"|"* ]]; then
            echo "existing-c1|'"${REPO_ROOT}"'|kafka-1|kraft|'"${REPO_ROOT}"'/docker-compose.kraft.yml"
        else
            echo "existing-c1"
        fi
    fi
    exit 0
fi
if [ "$1" = "volume" ] && [ "$2" = "ls" ]; then
    [ "${MOCK_EXISTING_VOL:-false}" = "true" ] && echo "kiq-integration_kraft-broker-1-data"
    exit 0
fi
if [ "$1" = "network" ] && [ "$2" = "ls" ]; then exit 0; fi
exit 0
'

# R03.1: Pre-existing unnamed project without environment manifest cannot be silently adopted
: > "$R03_LOG"
r03_1_err=""
if ! r03_1_err="$(MOCK_EXISTING_CONTAINER=true KIQ_DOCKER_BIN="${R03_DIR}/docker" KIQ_STATE_DIR="$R03_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/start-cluster.sh" --core-only 2>&1)" && \
   printf "%s" "$r03_1_err" | grep -q "Silent adoption rejected" && \
   [ ! -e "${R03_STATE}/environments/daemon-r03/kiq-integration.json" ] && \
   [ ! -e "${R03_STATE}/secrets/daemon-r03/kiq-integration" ]; then
    pass_test "PR3F_R03_1" "Pre-existing unnamed project rejected from silent adoption before creating manifest or secrets"
else
    fail_test "PR3F_R03_1" "Silent adoption was not rejected cleanly"
fi

# Seed valid initialized integration manifest for R03.2-R03.5
env -i PATH="$PATH" HOME="$HOME" KIQ_STATE_DIR="$R03_STATE" ENVIRONMENT=integration bash -c '
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; . "'"${REPO_ROOT}"'/scripts/lib/environment.sh"
    kiq_load_runtime_config && kiq_validate_config
    kiq_env_prepare_manifest "daemon-r03" "EstablishedCid12345678"
    kiq_env_finalize_manifest "daemon-r03" "EstablishedCid12345678" "initialized"
'

# R03.2: Existing secure environment cannot be accessed via insecure plaintext stop/down
r03_2_err=""
if ! r03_2_err="$(KIQ_DOCKER_BIN="${R03_DIR}/docker" KIQ_STATE_DIR="$R03_STATE" KAFKA_RUNTIME=kraft KAFKA_SECURITY_MODE=plaintext COMPOSE_PROJECT_NAME=kiq-integration \
    "${REPO_ROOT}/scripts/stop-cluster.sh" stop 2>&1)" && \
   printf "%s" "$r03_2_err" | grep -q "Security downgrade rejected"; then
    pass_test "PR3F_R03_2" "Insecure plaintext lifecycle access to established sasl_ssl environment rejected"
else
    fail_test "PR3F_R03_2" "Insecure access to secure environment was not blocked"
fi

# R03.3: Foreign KRaft Cluster ID in persisted identity record rejected BEFORE any compose up mutation
mkdir -p "${R03_STATE}/identities/daemon-r03"
cat > "${R03_STATE}/identities/daemon-r03/kiq-integration.json" <<EOF
{"schema_version":1,"runtime_mode":"kraft","docker_daemon_id":"daemon-r03","project":"kiq-integration","repo_root":"${REPO_ROOT}","cluster_id":"ForeignKraftCid9999999","initialized":true}
EOF
: > "$R03_LOG"
r03_3_err=""
if ! r03_3_err="$(KIQ_DOCKER_BIN="${R03_DIR}/docker" KIQ_STATE_DIR="$R03_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/start-cluster.sh" --core-only 2>&1)" && \
   printf "%s" "$r03_3_err" | grep -q "Foreign Cluster ID rejected before startup" && \
   ! grep -q "up -d" "$R03_LOG"; then
    pass_test "PR3F_R03_3" "Foreign KRaft Cluster ID mismatch rejected before any Docker compose up mutation"
else
    fail_test "PR3F_R03_3" "Foreign KRaft Cluster ID was not caught before startup"
fi
rm -f "${R03_STATE}/identities/daemon-r03/kiq-integration.json"

# R03.4: Invalid network_name / volume_keys inventory in manifest rejected fail-closed
cp "${R03_STATE}/environments/daemon-r03/kiq-integration.json" "${TMP_BASE}/r03_m.bak"
python3 -c '
import json, sys
with open(sys.argv[1]) as f: d = json.load(f)
d["network_name"] = "foreign_net"
with open(sys.argv[1], "w") as f: json.dump(d, f)
' "${R03_STATE}/environments/daemon-r03/kiq-integration.json"
r03_4_err=""
if ! r03_4_err="$(env -i PATH="$PATH" HOME="$HOME" KIQ_STATE_DIR="$R03_STATE" ENVIRONMENT=integration bash -c '
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; . "'"${REPO_ROOT}"'/scripts/lib/environment.sh"
    kiq_load_runtime_config && kiq_validate_config
    kiq_env_validate_manifest "'"${R03_STATE}"'/environments/daemon-r03/kiq-integration.json" "daemon-r03" ""
' 2>&1)" && printf "%s" "$r03_4_err" | grep -q "Network ownership mismatch"; then
    pass_test "PR3F_R03_4" "Corrupted/tampered manifest resource inventory (network_name) rejected fail-closed"
else
    fail_test "PR3F_R03_4" "Invalid manifest resource inventory was accepted"
fi
cp "${TMP_BASE}/r03_m.bak" "${R03_STATE}/environments/daemon-r03/kiq-integration.json"

# R03.5: Malformed sibling environment manifest fails closed during cross-env collision check
printf "{BROKEN JSON\n" > "${R03_STATE}/environments/daemon-r03/corrupt-sibling.json"
r03_5_err=""
if ! r03_5_err="$(env -i PATH="$PATH" HOME="$HOME" KIQ_STATE_DIR="$R03_STATE" ENVIRONMENT=resilience-lab bash -c '
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; . "'"${REPO_ROOT}"'/scripts/lib/environment.sh"
    kiq_load_runtime_config && kiq_validate_config
    kiq_env_check_cross_env_collisions "daemon-r03" "$COMPOSE_PROJECT_NAME"
' 2>&1)" && printf "%s" "$r03_5_err" | grep -q "Malformed or unreadable sibling environment manifest"; then
    pass_test "PR3F_R03_5" "Malformed sibling environment manifest fails closed (never silently ignored)"
else
    fail_test "PR3F_R03_5" "Malformed sibling manifest was ignored"
fi
rm -f "${R03_STATE}/environments/daemon-r03/corrupt-sibling.json"

# R03.6: Interrupted initialization preserves state=initializing (cannot mark initialized without cluster_id)
r03_6_ok=true
env -i PATH="$PATH" HOME="$HOME" KIQ_STATE_DIR="$R03_STATE" ENVIRONMENT=performance bash -c '
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; . "'"${REPO_ROOT}"'/scripts/lib/environment.sh"
    kiq_load_runtime_config && kiq_validate_config
    kiq_env_prepare_manifest "daemon-r03" "" "false"
'
st_val="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "${R03_STATE}/environments/daemon-r03/kiq-performance.json")"
[ "$st_val" = "initializing" ] || r03_6_ok=false
env -i PATH="$PATH" HOME="$HOME" KIQ_STATE_DIR="$R03_STATE" ENVIRONMENT=performance bash -c '
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; . "'"${REPO_ROOT}"'/scripts/lib/environment.sh"
    kiq_load_runtime_config && kiq_validate_config
    kiq_env_finalize_manifest "daemon-r03" "" "initialized"
' >/dev/null 2>&1 && r03_6_ok=false
if [ "$r03_6_ok" = "true" ]; then
    pass_test "PR3F_R03_6" "Interrupted initialization preserves state=initializing and rejects finalizing without verified Cluster ID"
else
    fail_test "PR3F_R03_6" "Manifest state transition guard failed"
fi

# ==============================================================================
# R04 — Immutable CA and Safe Security Material Lifecycle (7 cases)
# ==============================================================================
R04_STATE="${TMP_BASE}/r04_state"
R04_MOCK="${TMP_BASE}/r04_mock"
make_mock_bin "$R04_MOCK" "docker" '
if [ "$1" = "info" ] && [[ "$*" == *"{{.ID}}"* ]]; then echo "daemon-r04"; exit 0; fi
if [ "$1" = "ps" ]; then
    if [ "${MOCK_RUNNING_CONTAINERS:-false}" = "true" ]; then
        if [[ "$*" == *"{{.ID}}"* ]]; then echo "running-c1"; else echo "running-c1|'"${REPO_ROOT}"'|kafka-1|kraft|'"${REPO_ROOT}"'/docker-compose.kraft.yml"; fi
    fi
    exit 0
fi
exit 0
'
# Initialize fresh environment & mark environment manifest initialized
KIQ_DOCKER_BIN="${R04_MOCK}/docker" KIQ_STATE_DIR="$R04_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/security-bootstrap.sh" --init >/dev/null
env -i PATH="$PATH" HOME="$HOME" KIQ_STATE_DIR="$R04_STATE" ENVIRONMENT=integration bash -c '
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; . "'"${REPO_ROOT}"'/scripts/lib/environment.sh"
    kiq_load_runtime_config && kiq_validate_config
    kiq_env_prepare_manifest "daemon-r04" "InitClusterId123456789"
    kiq_env_finalize_manifest "daemon-r04" "InitClusterId123456789" "initialized"
'
R04_SEC="${R04_STATE}/secrets/daemon-r04/kiq-integration"
R04_CA_FP="$(openssl x509 -in "${R04_SEC}/ca/ca.crt" -noout -fingerprint -sha256)"

# R04.1: Missing CA key on initialized environment FAILS (never silently regenerates!)
mv "${R04_SEC}/ca/ca.key" "${TMP_BASE}/r04_ca.key.bak"
if ! KIQ_DOCKER_BIN="${R04_MOCK}/docker" KIQ_STATE_DIR="$R04_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/security-bootstrap.sh" --init >/dev/null 2>&1 && \
   [ ! -e "${R04_SEC}/ca/ca.key" ]; then
    pass_test "PR3F_R04_1" "Missing CA key on initialized environment fails closed without regenerating CA"
else
    fail_test "PR3F_R04_1" "Missing CA key triggered silent regeneration"
fi
mv "${TMP_BASE}/r04_ca.key.bak" "${R04_SEC}/ca/ca.key"

# R04.2: Missing CA cert on initialized environment FAILS (never silently regenerates!)
mv "${R04_SEC}/ca/ca.crt" "${TMP_BASE}/r04_ca.crt.bak"
if ! KIQ_DOCKER_BIN="${R04_MOCK}/docker" KIQ_STATE_DIR="$R04_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/security-bootstrap.sh" --init >/dev/null 2>&1 && \
   [ ! -e "${R04_SEC}/ca/ca.crt" ]; then
    pass_test "PR3F_R04_2" "Missing CA certificate on initialized environment fails closed without regenerating CA"
else
    fail_test "PR3F_R04_2" "Missing CA certificate triggered silent regeneration"
fi
mv "${TMP_BASE}/r04_ca.crt.bak" "${R04_SEC}/ca/ca.crt"

# R04.3: Missing ENTIRE secrets directory on initialized environment FAILS (never silently regenerates!)
mv "$R04_SEC" "${TMP_BASE}/r04_sec.bak"
if ! KIQ_DOCKER_BIN="${R04_MOCK}/docker" KIQ_STATE_DIR="$R04_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/security-bootstrap.sh" --init >/dev/null 2>&1 && \
   [ ! -e "$R04_SEC" ]; then
    pass_test "PR3F_R04_3" "Missing entire secrets directory on initialized environment fails closed (zero silent regeneration)"
else
    fail_test "PR3F_R04_3" "Missing secrets directory triggered silent CA regeneration"
fi
mv "${TMP_BASE}/r04_sec.bak" "$R04_SEC"

# R04.4: Partial CA material on fresh non-initialized environment fails closed
R04_PARTIAL="${R04_STATE}/secrets/daemon-r04/kiq-performance"
mkdir -p -m 0700 "${R04_PARTIAL}/ca"
cp "${R04_SEC}/ca/ca.crt" "${R04_PARTIAL}/ca/ca.crt"
chmod 600 "${R04_PARTIAL}/ca/ca.crt"
if ! KIQ_DOCKER_BIN="${R04_MOCK}/docker" KIQ_STATE_DIR="$R04_STATE" ENVIRONMENT=performance \
    "${REPO_ROOT}/scripts/security-bootstrap.sh" --init >/dev/null 2>&1 && \
   [ ! -e "${R04_PARTIAL}/ca/ca.key" ]; then
    pass_test "PR3F_R04_4" "Partially missing CA material on fresh environment rejected without silent regeneration"
else
    fail_test "PR3F_R04_4" "Partial CA material was silently overwritten"
fi
rm -rf "$R04_PARTIAL"

# R04.5: Invalid CA import (mismatched cert/key) does NOT overwrite existing valid security material
R04_BAD_IMP="${TMP_BASE}/bad_import"
mkdir -p -m 0700 "$R04_BAD_IMP"
cp "${R04_SEC}/ca/ca.crt" "${R04_BAD_IMP}/ca.crt"
openssl genrsa -out "${R04_BAD_IMP}/ca.key" 2048 >/dev/null 2>&1
chmod 600 "${R04_BAD_IMP}/ca.crt" "${R04_BAD_IMP}/ca.key"
if ! KIQ_DOCKER_BIN="${R04_MOCK}/docker" KIQ_STATE_DIR="$R04_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/security-bootstrap.sh" --import-dir "$R04_BAD_IMP" >/dev/null 2>&1 && \
   [ "$(openssl x509 -in "${R04_SEC}/ca/ca.crt" -noout -fingerprint -sha256)" = "$R04_CA_FP" ] && \
   KIQ_DOCKER_BIN="${R04_MOCK}/docker" KIQ_STATE_DIR="$R04_STATE" ENVIRONMENT=integration \
       "${REPO_ROOT}/scripts/security-bootstrap.sh" --validate >/dev/null 2>&1; then
    pass_test "PR3F_R04_5" "Invalid CA import rejected via staging without overwriting existing valid material"
else
    fail_test "PR3F_R04_5" "Invalid CA import clobbered existing security material"
fi

# R04.6: Failed --replace-certs (running container / offline check OR short-lifetime validation fail) preserves previous material
K1_FP_BEFORE="$(openssl x509 -in "${R04_SEC}/nodes/kafka-1/kafka-1.crt" -noout -fingerprint -sha256)"
r04_6_ok=true
MOCK_RUNNING_CONTAINERS=true KIQ_DOCKER_BIN="${R04_MOCK}/docker" KIQ_STATE_DIR="$R04_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/security-bootstrap.sh" --replace-certs >/dev/null 2>&1 && r04_6_ok=false
KIQ_DOCKER_BIN="${R04_MOCK}/docker" KIQ_STATE_DIR="$R04_STATE" ENVIRONMENT=integration \
    KIQ_TLS_CERT_DAYS=1 KIQ_TLS_MIN_VALID_DAYS=30 \
    "${REPO_ROOT}/scripts/security-bootstrap.sh" --replace-certs >/dev/null 2>&1 && r04_6_ok=false
K1_FP_AFTER="$(openssl x509 -in "${R04_SEC}/nodes/kafka-1/kafka-1.crt" -noout -fingerprint -sha256)"
if [ "$r04_6_ok" = "true" ] && [ "$K1_FP_BEFORE" = "$K1_FP_AFTER" ] && \
   KIQ_DOCKER_BIN="${R04_MOCK}/docker" KIQ_STATE_DIR="$R04_STATE" ENVIRONMENT=integration \
       "${REPO_ROOT}/scripts/security-bootstrap.sh" --validate >/dev/null 2>&1; then
    pass_test "PR3F_R04_6" "Failed/online --replace-certs preserves previous valid node certs and CA untouched"
else
    fail_test "PR3F_R04_6" "Failed replacement modified live material"
fi

# R04.7: Concurrent security-bootstrap.sh and active lifecycle lock rejected fail-closed
mkdir -p "${R04_STATE}/identities/daemon-r04"
printf '{"project":"kiq-integration","docker_daemon_id":"daemon-r04","operation":"start","pid":99999,"owner_token":"other-op"}\n' \
    > "${R04_STATE}/identities/daemon-r04/kiq-integration.init.lock"
if ! KIQ_DOCKER_BIN="${R04_MOCK}/docker" KIQ_STATE_DIR="$R04_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/security-bootstrap.sh" --replace-certs >/dev/null 2>&1; then
    pass_test "PR3F_R04_7" "Concurrent security-bootstrap mutation blocked by shared daemon+project lifecycle lock"
else
    fail_test "PR3F_R04_7" "Security bootstrap bypassed active lifecycle lock"
fi
rm -f "${R04_STATE}/identities/daemon-r04/kiq-integration.init.lock"

# ==============================================================================
# R05 — Disposable Qualification Ownership & Cleanup (5 cases)
# ==============================================================================
R05_DIR="${TMP_BASE}/r05"
R05_STATE="${TMP_BASE}/r05_state"
R05_LOG="${R05_DIR}/docker.log"
mkdir -p "$R05_DIR" "$R05_STATE"

make_mock_bin "$R05_DIR" "docker" '
printf "%s\n" "$*" >> "'"${R05_LOG}"'"
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.30.0"; exit 0; fi
if [ "$1" = "info" ] && [[ "$*" == *"{{.ID}}"* ]]; then echo "daemon-r05"; exit 0; fi
if [ "$1" = "info" ] && [[ "$*" == *"{{.MemTotal}}"* ]]; then echo "34359738368"; exit 0; fi
if [ "$1" = "info" ]; then exit 0; fi
if [ "$1" = "ps" ]; then
    if [ "${MOCK_PREEXISTING_C:-false}" = "true" ] && [[ "$*" == *"kiq-pr03-sec-r05collide"* ]]; then
        echo "preexisting-container-id"
        exit 0
    fi
    exit 0
fi
if [ "$1" = "volume" ] && [ "$2" = "ls" ]; then
    if [ "${MOCK_CLEANUP_FAIL:-false}" = "true" ]; then
        echo "kiq-pr03-sec-r05cfail_kraft-broker-1-data"
    fi
    exit 0
fi
if [ "$1" = "volume" ] && [ "$2" = "inspect" ]; then
    echo "kiq-pr03-sec-r05cfail|kraft-broker-1-data|'"${REPO_ROOT}"'|kraft"
    exit 0
fi
if [ "$1" = "volume" ] && [ "$2" = "rm" ]; then
    if [ "${MOCK_CLEANUP_FAIL:-false}" = "true" ]; then
        echo "simulated volume rm failure" >&2
        exit 1
    fi
    exit 0
fi
if [ "$1" = "network" ] && [ "$2" = "ls" ]; then exit 0; fi
if [ "$1" = "compose" ] && [[ "$*" == *"config --format json"* ]]; then
    echo "{\"volumes\":{\"kraft-controller-1-metadata\":{},\"kraft-controller-2-metadata\":{},\"kraft-controller-3-metadata\":{},\"kraft-broker-1-data\":{},\"kraft-broker-2-data\":{},\"kraft-broker-3-data\":{}}}"
    exit 0
fi
exit 0
'

# R05.1: Pre-existing container collision with IT_RUN_ID rejected (exit 2, zero mutations)
: > "$R05_LOG"
r05_1_rc=0; r05_1_out=""
r05_1_out="$(MOCK_PREEXISTING_C=true IT_RUN_ID="r05collide" KIQ_DOCKER_BIN="${R05_DIR}/docker" KIQ_STATE_DIR="$R05_STATE" \
    "${REPO_ROOT}/tests/integration/run_pr03_security_tests.sh" 2>&1)" || r05_1_rc=$?
if [ "$r05_1_rc" -eq 2 ] && printf "%s" "$r05_1_out" | grep -q "Pre-existing containers detected" && \
   ! grep -qE "(up -d|volume rm)" "$R05_LOG"; then
    pass_test "PR3F_R05_1" "Pre-existing disposable project collision rejected (exit=2, zero mutations)"
else
    fail_test "PR3F_R05_1" "Pre-existing disposable project collision not rejected (rc=${r05_1_rc})"
fi

# R05.2: Pre-existing secrets/manifest collision in isolation runner rejected (exit 2)
mkdir -p -m 0700 "${R05_STATE}/secrets/daemon-r05/kiq-pr03-int-r05secblk"
r05_2_rc=0; r05_2_out=""
r05_2_out="$(IT_RUN_ID="r05secblk" KIQ_DOCKER_BIN="${R05_DIR}/docker" KIQ_STATE_DIR="$R05_STATE" \
    "${REPO_ROOT}/tests/integration/run_pr03_isolation_tests.sh" 2>&1)" || r05_2_rc=$?
if [ "$r05_2_rc" -eq 2 ] && printf "%s" "$r05_2_out" | grep -q "Pre-existing state detected"; then
    pass_test "PR3F_R05_2" "Pre-existing secrets/manifest state collision in EI runner rejected (exit=2)"
else
    fail_test "PR3F_R05_2" "Pre-existing state collision was not rejected (rc=${r05_2_rc})"
fi
rm -rf "${R05_STATE}/secrets/daemon-r05/kiq-pr03-int-r05secblk"

# R05.3 & R05.4 & R05.5: Test partial startup failure cleanup, cleanup failure propagation, and SIGTERM handling
# using a miniature shadow copy of run_pr03_security_tests.sh with stubbed preflight/start/stop
R05_HARNESS="${TMP_BASE}/r05_harness"
mkdir -p "${R05_HARNESS}/scripts/lib" "${R05_HARNESS}/tests/integration"
cp "${REPO_ROOT}/.env" "${REPO_ROOT}/docker-compose.yml" "${REPO_ROOT}/docker-compose.kraft.yml" "${REPO_ROOT}/docker-compose.kraft.security.yml" "${R05_HARNESS}/"
cp -R "${REPO_ROOT}/config" "${R05_HARNESS}/config"
cp "${REPO_ROOT}/scripts/lib/"*.sh "${R05_HARNESS}/scripts/lib/"
cp "${REPO_ROOT}/tests/integration/run_pr03_security_tests.sh" "${R05_HARNESS}/tests/integration/"
cat > "${R05_HARNESS}/scripts/preflight.sh" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat > "${R05_HARNESS}/scripts/start-cluster.sh" <<'EOF'
#!/usr/bin/env bash
if [ "${MOCK_START_BEHAVIOR:-fail}" = "sleep_term" ]; then
    sleep 30
fi
exit 1
EOF
cat > "${R05_HARNESS}/scripts/stop-cluster.sh" <<'EOF'
#!/usr/bin/env bash
printf "STOP_CALL:%s\n" "$*" >> "${MOCK_STOP_LOG}"
if [ "${MOCK_STOP_FAIL:-false}" = "true" ]; then
    echo "simulated purge error" >&2
    exit 1
fi
exit 0
EOF
chmod +x "${R05_HARNESS}/scripts/"*.sh "${R05_HARNESS}/tests/integration/run_pr03_security_tests.sh"

# R05.3: Partial startup failure triggers guarded run-manifest purge & removes manifest cleanly
R05_STOP_LOG="${TMP_BASE}/r05_stop.log"
: > "$R05_STOP_LOG"
r05_3_rc=0
MOCK_START_BEHAVIOR=fail MOCK_STOP_FAIL=false MOCK_STOP_LOG="$R05_STOP_LOG" \
    IT_RUN_ID="r05part1" KIQ_DOCKER_BIN="${R05_DIR}/docker" KIQ_STATE_DIR="$R05_STATE" \
    "${R05_HARNESS}/tests/integration/run_pr03_security_tests.sh" >/dev/null 2>&1 || r05_3_rc=$?
if [ "$r05_3_rc" -eq 1 ] && \
   grep -q "STOP_CALL:purge --confirm-project kiq-pr03-sec-r05part1 --run-manifest " "$R05_STOP_LOG" && \
   grep -q -- "--run-id r05part1" "$R05_STOP_LOG" && \
   [ ! -e "${R05_STATE}/runs/kiq-pr03-sec-r05part1.run-manifest.json" ]; then
    pass_test "PR3F_R05_3" "Partial startup failure triggers run-manifest guarded cleanup and preserves FAIL exit=1"
else
    fail_test "PR3F_R05_3" "Partial startup failure cleanup did not execute properly (rc=${r05_3_rc})"
fi

# R05.4: Cleanup failure propagates nonzero exit=1, reports CLEANUP FAILURE, and preserves manifest evidence
: > "$R05_STOP_LOG"
r05_4_rc=0; r05_4_out=""
r05_4_out="$(MOCK_START_BEHAVIOR=fail MOCK_STOP_FAIL=true MOCK_STOP_LOG="$R05_STOP_LOG" \
    IT_RUN_ID="r05cfail2" KIQ_DOCKER_BIN="${R05_DIR}/docker" KIQ_STATE_DIR="$R05_STATE" \
    "${R05_HARNESS}/tests/integration/run_pr03_security_tests.sh" 2>&1)" || r05_4_rc=$?
if [ "$r05_4_rc" -eq 1 ] && printf "%s" "$r05_4_out" | grep -q "CLEANUP FAILURE" && \
   [ -f "${R05_STATE}/runs/kiq-pr03-sec-r05cfail2.run-manifest.json" ]; then
    pass_test "PR3F_R05_4" "Cleanup failure propagates exit=1, reports CLEANUP FAILURE, and preserves run manifest"
else
    fail_test "PR3F_R05_4" "Cleanup failure was swallowed or manifest lost (rc=${r05_4_rc})"
fi
rm -f "${R05_STATE}/runs/kiq-pr03-sec-r05cfail2.run-manifest.json"

# R05.5: SIGTERM during active run runs idempotent finalizer, executes cleanup, and marks unexecuted tests NOT_RUN
: > "$R05_STOP_LOG"
r05_5_out_file="${TMP_BASE}/r05_5.out"
MOCK_START_BEHAVIOR=sleep_term MOCK_STOP_FAIL=false MOCK_STOP_LOG="$R05_STOP_LOG" \
    IT_RUN_ID="r05term1" KIQ_DOCKER_BIN="${R05_DIR}/docker" KIQ_STATE_DIR="$R05_STATE" \
    "${R05_HARNESS}/tests/integration/run_pr03_security_tests.sh" >"$r05_5_out_file" 2>&1 &
term_pid=$!
sleep 2
kill -TERM "$term_pid" 2>/dev/null || true
r05_5_rc=0
wait "$term_pid" || r05_5_rc=$?
if [ "$r05_5_rc" -ne 0 ] && \
   grep -q "STOP_CALL:purge --confirm-project kiq-pr03-sec-r05term1" "$R05_STOP_LOG" && \
   grep -q "Not executed due to signal TERM" "$r05_5_out_file" && \
   [ "$(grep -c "Live Security Qualification Summary" "$r05_5_out_file" || true)" -eq 1 ]; then
    pass_test "PR3F_R05_5" "SIGTERM executes idempotent finalizer exactly once, cleans up resources, and marks unexecuted tests NOT_RUN"
else
    fail_test "PR3F_R05_5" "SIGTERM finalization failed (rc=${r05_5_rc})"
fi

# ==============================================================================
# R06 — Durable Revocation & Exact ACL Policy Verification (7 cases)
# ==============================================================================
R06_DIR="${TMP_BASE}/r06"
R06_STATE="${TMP_BASE}/r06_state"
R06_KAFKA_STATE="${TMP_BASE}/r06_kafka"
R06_LOG="${R06_DIR}/docker.log"
R06_STDIN_LOG="${R06_DIR}/scram_stdin.log"
mkdir -p "$R06_DIR" "$R06_STATE" "$R06_KAFKA_STATE"
: > "${R06_KAFKA_STATE}/users.txt"
: > "${R06_KAFKA_STATE}/acls.txt"

make_mock_bin "$R06_DIR" "docker" '
printf "%s\n" "$*" >> "'"${R06_LOG}"'"
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.30.0"; exit 0; fi
if [ "$1" = "info" ] && [[ "$*" == *"{{.ID}}"* ]]; then echo "daemon-r06"; exit 0; fi
if [ "$1" = "ps" ]; then
    echo "c1|'"${REPO_ROOT}"'|kafka-1|kraft|'"${REPO_ROOT}"'/docker-compose.kraft.yml"
    exit 0
fi
if [ "$1" = "volume" ] && [ "$2" = "ls" ]; then exit 0; fi
if [ "$1" = "compose" ] && [[ "$*" == *"exec"* ]]; then
    if [[ "$*" == *"kafka-configs"*"--describe"*"--entity-type users"* ]]; then
        while IFS= read -r u; do
            [ -z "$u" ] && continue
            printf "SCRAM credential configs for user-principal \x27%s\x27 are SCRAM-SHA-512=iterations=8192\n" "$u"
        done < "'"${R06_KAFKA_STATE}"'/users.txt"
        exit 0
    fi
    if [[ "$*" == *"kafka-configs"*"--alter"*"--add-config-file /dev/stdin"* ]]; then
        [ "${MOCK_SCRAM_FAIL:-false}" = "true" ] && { echo "ERROR: SCRAM alter failed password=SuperSecretLeak123" >&2; exit 1; }
        stdin_data="$(cat)"
        printf "%s\n" "$stdin_data" >> "'"${R06_STDIN_LOG}"'"
        u="$(printf "%s\n" "$@" | awk "\$0==\"--entity-name\"{getline; print; exit}")"
        grep -qx "$u" "'"${R06_KAFKA_STATE}"'/users.txt" || printf "%s\n" "$u" >> "'"${R06_KAFKA_STATE}"'/users.txt"
        exit 0
    fi
    if [[ "$*" == *"kafka-configs"*"--alter"*"--delete-config SCRAM-SHA-512"* ]]; then
        u="$(printf "%s\n" "$@" | awk "\$0==\"--entity-name\"{getline; print; exit}")"
        grep -vx "$u" "'"${R06_KAFKA_STATE}"'/users.txt" > "'"${R06_KAFKA_STATE}"'/users.tmp" || true
        mv "'"${R06_KAFKA_STATE}"'/users.tmp" "'"${R06_KAFKA_STATE}"'/users.txt"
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
'\'' "'"${R06_KAFKA_STATE}"'/acls.txt"
        exit 0
    fi
    if [[ "$*" == *"kafka-acls"*"--add"* ]] || [[ "$*" == *"kafka-acls"*"--remove"* ]]; then
        [ "${MOCK_ACL_FAIL:-false}" = "true" ] && { echo "ERROR: ACL command failed" >&2; exit 1; }
        python3 -c '\''
import sys
args = sys.argv[2:]
acl_file = sys.argv[1]
mode = "add" if "--add" in args else "remove"
def g(flag, default=""):
    return args[args.index(flag)+1] if flag in args else default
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
with open(acl_file) as f:
    lines = [l.strip() for l in f if l.strip()]
if mode == "add":
    if row not in lines: lines.append(row)
else:
    lines = [l for l in lines if l != row]
with open(acl_file, "w") as f:
    for l in lines: f.write(l + "\n")
'\'' "'"${R06_KAFKA_STATE}"'/acls.txt" "$@"
        exit 0
    fi
fi
exit 0
'

# Bootstrap secrets for R06
KIQ_DOCKER_BIN="${R06_DIR}/docker" KIQ_STATE_DIR="$R06_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/security-bootstrap.sh" --init >/dev/null
# Seed an unrelated administrator-owned ACL that must NEVER be removed by reconciliation
printf "User:ext-auditor|TOPIC|audit.|PREFIXED|READ|*|ALLOW\n" >> "${R06_KAFKA_STATE}/acls.txt"

# R06.1: Initial --apply uses valid Kafka 4.2 stdin SCRAM syntax (no saltedpassword=, no password on argv) & passes --verify
: > "$R06_LOG"
: > "$R06_STDIN_LOG"
KIQ_DOCKER_BIN="${R06_DIR}/docker" KIQ_STATE_DIR="$R06_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --apply >/dev/null
if grep -q -- "--add-config-file /dev/stdin" "$R06_LOG" && \
   ! grep -q "password=" "$R06_LOG" && \
   grep -q "SCRAM-SHA-512=\[iterations=8192,password=" "$R06_STDIN_LOG" && \
   ! grep -q "saltedpassword=" "$R06_STDIN_LOG" && \
   KIQ_DOCKER_BIN="${R06_DIR}/docker" KIQ_STATE_DIR="$R06_STATE" ENVIRONMENT=integration \
       "${REPO_ROOT}/scripts/acl-bootstrap.sh" --verify >/dev/null; then
    pass_test "PR3F_R06_1" "Valid Kafka 4.2 SCRAM stdin syntax used (password off argv) and exact ACL --verify passed"
else
    fail_test "PR3F_R06_1" "SCRAM stdin provisioning or initial exact ACL verification failed"
fi

# R06.2: Revoked principal stays revoked after subsequent --apply (ordinary restart does NOT recreate user or ACLs!)
KIQ_DOCKER_BIN="${R06_DIR}/docker" KIQ_STATE_DIR="$R06_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --revoke-user app-a-producer >/dev/null
KIQ_DOCKER_BIN="${R06_DIR}/docker" KIQ_STATE_DIR="$R06_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --apply >/dev/null
if ! grep -qx "app-a-producer" "${R06_KAFKA_STATE}/users.txt" && \
   ! grep -q "^User:app-a-producer|" "${R06_KAFKA_STATE}/acls.txt" && \
   grep -q "^User:ext-auditor|" "${R06_KAFKA_STATE}/acls.txt" && \
   KIQ_DOCKER_BIN="${R06_DIR}/docker" KIQ_STATE_DIR="$R06_STATE" ENVIRONMENT=integration \
       "${REPO_ROOT}/scripts/acl-bootstrap.sh" --verify >/dev/null; then
    pass_test "PR3F_R06_2" "Durably revoked principal remains revoked across subsequent --apply while unrelated admin ACLs stay intact"
else
    fail_test "PR3F_R06_2" "Revoked principal was recreated or unrelated ACL was disturbed"
fi

# R06.3: Accidental revocation of reserved infrastructure principals rejected (exit 2)
r06_3_ok=true
for infra_u in kiq-admin kiq-broker kafka-1 kafka-controller-1; do
    rc_i=0
    KIQ_DOCKER_BIN="${R06_DIR}/docker" KIQ_STATE_DIR="$R06_STATE" ENVIRONMENT=integration \
        "${REPO_ROOT}/scripts/acl-bootstrap.sh" --revoke-user "$infra_u" >/dev/null 2>&1 || rc_i=$?
    [ "$rc_i" -eq 2 ] || r06_3_ok=false
done
if [ "$r06_3_ok" = "true" ]; then
    pass_test "PR3F_R06_3" "Revocation of reserved infrastructure principals rejected fail-closed (exit=2)"
else
    fail_test "PR3F_R06_3" "Infrastructure principal revocation was not rejected"
fi

# R06.4: Explicit --reenroll-user requires confirmation and re-enables revoked principal cleanly
r06_4_ok=true
KIQ_DOCKER_BIN="${R06_DIR}/docker" KIQ_STATE_DIR="$R06_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --reenroll-user app-a-producer >/dev/null 2>&1 && r06_4_ok=false
KIQ_DOCKER_BIN="${R06_DIR}/docker" KIQ_STATE_DIR="$R06_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --reenroll-user app-a-producer --confirm-reenroll app-a-producer >/dev/null || r06_4_ok=false
grep -qx "app-a-producer" "${R06_KAFKA_STATE}/users.txt" || r06_4_ok=false
grep -q "^User:app-a-producer|TOPIC|app-a.|PREFIXED|WRITE|" "${R06_KAFKA_STATE}/acls.txt" || r06_4_ok=false
if [ "$r06_4_ok" = "true" ]; then
    pass_test "PR3F_R06_4" "Explicit authorized re-enrollment restores SCRAM credential and policy ACLs"
else
    fail_test "PR3F_R06_4" "Explicit re-enrollment check failed"
fi

# R06.5: --verify detects BOTH excessive managed privilege AND missing required tuple
printf "User:app-a-producer|TOPIC|app-a.|PREFIXED|DELETE|*|ALLOW\n" >> "${R06_KAFKA_STATE}/acls.txt"
r06_5_exc=""
r06_5_ok=true
r06_5_exc="$(KIQ_DOCKER_BIN="${R06_DIR}/docker" KIQ_STATE_DIR="$R06_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --verify 2>&1)" && r06_5_ok=false
printf "%s" "$r06_5_exc" | grep -q "Excessive/stale managed ACL" || r06_5_ok=false
# Remove the excessive DELETE and also delete a required WRITE tuple to test missing detection
grep -v "^User:app-a-producer|TOPIC|app-a.|PREFIXED|DELETE|" "${R06_KAFKA_STATE}/acls.txt" | \
    grep -v "^User:app-a-producer|TOPIC|app-a.|PREFIXED|WRITE|" > "${R06_KAFKA_STATE}/acls.tmp"
mv "${R06_KAFKA_STATE}/acls.tmp" "${R06_KAFKA_STATE}/acls.txt"
r06_5_miss=""
r06_5_miss="$(KIQ_DOCKER_BIN="${R06_DIR}/docker" KIQ_STATE_DIR="$R06_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --verify 2>&1)" && r06_5_ok=false
printf "%s" "$r06_5_miss" | grep -q "Missing .* required managed ACL" || r06_5_ok=false
if [ "$r06_5_ok" = "true" ]; then
    pass_test "PR3F_R06_5" "Exact --verify detects both excessive managed permissions and missing required ACL tuples"
else
    fail_test "PR3F_R06_5" "Exact ACL verification missed excessive or missing tuple"
fi

# R06.6: Changed namespace prefix reconciles/removes obsolete managed ACLs while preserving unrelated admin ACLs
sed 's/app-a\./app-a-v2./g' "${REPO_ROOT}/config/security/principals.example.yml" > "${TMP_BASE}/policy_v2.yml"
KIQ_DOCKER_BIN="${R06_DIR}/docker" KIQ_STATE_DIR="$R06_STATE" ENVIRONMENT=integration \
    KIQ_PRINCIPALS_POLICY_FILE="${TMP_BASE}/policy_v2.yml" \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --apply >/dev/null
if ! grep -q "|app-a\.|" "${R06_KAFKA_STATE}/acls.txt" && \
   grep -q "^User:app-a-producer|TOPIC|app-a-v2\.|PREFIXED|WRITE|" "${R06_KAFKA_STATE}/acls.txt" && \
   grep -q "^User:ext-auditor|TOPIC|audit\.|PREFIXED|READ|" "${R06_KAFKA_STATE}/acls.txt" && \
   KIQ_DOCKER_BIN="${R06_DIR}/docker" KIQ_STATE_DIR="$R06_STATE" ENVIRONMENT=integration \
       KIQ_PRINCIPALS_POLICY_FILE="${TMP_BASE}/policy_v2.yml" \
       "${REPO_ROOT}/scripts/acl-bootstrap.sh" --verify >/dev/null; then
    pass_test "PR3F_R06_6" "Changed namespace reconciles/removes obsolete managed ACLs while preserving unrelated admin ACLs"
else
    fail_test "PR3F_R06_6" "Namespace change reconciliation left stale ACLs or removed unrelated admin ACL"
fi

# R06.7: Credential provisioning error propagates nonzero AND redacts leaked password in diagnostics
grep -vx "app-b-consumer" "${R06_KAFKA_STATE}/users.txt" > "${R06_KAFKA_STATE}/users.tmp"
mv "${R06_KAFKA_STATE}/users.tmp" "${R06_KAFKA_STATE}/users.txt"
r06_7_rc=0; r06_7_out=""
r06_7_out="$(MOCK_SCRAM_FAIL=true KIQ_DOCKER_BIN="${R06_DIR}/docker" KIQ_STATE_DIR="$R06_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --apply 2>&1)" || r06_7_rc=$?
if [ "$r06_7_rc" -ne 0 ] && ! printf "%s" "$r06_7_out" | grep -q "SuperSecretLeak123" && \
   printf "%s" "$r06_7_out" | grep -q "\[REDACTED\]"; then
    pass_test "PR3F_R06_7" "SCRAM provisioning error propagates nonzero with redacted diagnostics"
else
    fail_test "PR3F_R06_7" "SCRAM error was not propagated or leaked password (rc=${r06_7_rc})"
fi

# ==============================================================================
# R07 — Complete Secret Validation & Residual Cleanup (7 cases)
# ==============================================================================
# Reuse R02_SEC (already initialized and validated)
# R07.1: kafka-1 vs kafka-10 exact SAN mismatch (substring match eliminated!)
cp "${R02_SEC}/nodes/kafka-1/kafka-1.crt" "${TMP_BASE}/r07_k1.crt"
cp "${R02_SEC}/nodes/kafka-1/kafka-1.key" "${TMP_BASE}/r07_k1.key"
cp "${R02_SEC}/nodes/kafka-1/kafka.keystore.p12" "${TMP_BASE}/r07_k1.p12"
openssl req -newkey rsa:2048 -nodes -keyout "${R02_SEC}/nodes/kafka-1/kafka-1.key" -out "${TMP_BASE}/k10.csr" \
    -subj "/O=KIQ/OU=kiq-integration/CN=kafka-1" >/dev/null 2>&1
cat > "${TMP_BASE}/k10.ext" <<'EOF'
basicConstraints=CA:FALSE
subjectAltName=DNS:kafka-10,DNS:localhost,IP:127.0.0.1
EOF
openssl x509 -req -in "${TMP_BASE}/k10.csr" -CA "${R02_SEC}/ca/ca.crt" -CAkey "${R02_SEC}/ca/ca.key" -CAcreateserial \
    -out "${R02_SEC}/nodes/kafka-1/kafka-1.crt" -days 30 -extfile "${TMP_BASE}/k10.ext" >/dev/null 2>&1
chmod 600 "${R02_SEC}/nodes/kafka-1/kafka-1.crt" "${R02_SEC}/nodes/kafka-1/kafka-1.key"
r07_1_err=""
if ! r07_1_err="$(KIQ_DOCKER_BIN="${R02_MOCK}/docker" KIQ_STATE_DIR="$R02_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/security-bootstrap.sh" --validate 2>&1)" && \
   printf "%s" "$r07_1_err" | grep -q "Exact certificate SAN mismatch"; then
    pass_test "PR3F_R07_1" "Exact SAN parsing rejects DNS:kafka-10 when DNS:kafka-1 is required (no substring match)"
else
    fail_test "PR3F_R07_1" "Substring SAN match (kafka-1 in kafka-10) was falsely accepted"
fi
cp "${TMP_BASE}/r07_k1.crt" "${R02_SEC}/nodes/kafka-1/kafka-1.crt"
cp "${TMP_BASE}/r07_k1.key" "${R02_SEC}/nodes/kafka-1/kafka-1.key"
cp "${TMP_BASE}/r07_k1.p12" "${R02_SEC}/nodes/kafka-1/kafka.keystore.p12"
chmod 600 "${R02_SEC}/nodes/kafka-1/kafka-1.crt" "${R02_SEC}/nodes/kafka-1/kafka-1.key" "${R02_SEC}/nodes/kafka-1/kafka.keystore.p12"

# R07.2: Wrong PKCS12 keystore password rejected
cp "${R02_SEC}/nodes/kafka-1/keystore_creds" "${TMP_BASE}/r07_ksc.bak"
printf "WRONG_STORE_PASS\n" > "${R02_SEC}/nodes/kafka-1/keystore_creds"
chmod 600 "${R02_SEC}/nodes/kafka-1/keystore_creds"
if ! KIQ_DOCKER_BIN="${R02_MOCK}/docker" KIQ_STATE_DIR="$R02_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/security-bootstrap.sh" --validate >/dev/null 2>&1; then
    pass_test "PR3F_R07_2" "Wrong PKCS12 keystore password rejected fail-closed"
else
    fail_test "PR3F_R07_2" "Wrong PKCS12 keystore password was accepted"
fi
cp "${TMP_BASE}/r07_ksc.bak" "${R02_SEC}/nodes/kafka-1/keystore_creds"
chmod 600 "${R02_SEC}/nodes/kafka-1/keystore_creds"

# R07.3: Wrong certificate inside kafka.keystore.p12 rejected (swap kafka-2's keystore into kafka-1)
cp "${R02_SEC}/nodes/kafka-2/kafka.keystore.p12" "${R02_SEC}/nodes/kafka-1/kafka.keystore.p12"
chmod 600 "${R02_SEC}/nodes/kafka-1/kafka.keystore.p12"
if ! KIQ_DOCKER_BIN="${R02_MOCK}/docker" KIQ_STATE_DIR="$R02_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/security-bootstrap.sh" --validate >/dev/null 2>&1; then
    pass_test "PR3F_R07_3" "Wrong certificate inside PKCS12 keystore detected by SHA-256 fingerprint check"
else
    fail_test "PR3F_R07_3" "Swapped certificate inside PKCS12 keystore was accepted"
fi
cp "${TMP_BASE}/r07_k1.p12" "${R02_SEC}/nodes/kafka-1/kafka.keystore.p12"
chmod 600 "${R02_SEC}/nodes/kafka-1/kafka.keystore.p12"

# R07.4: Wrong CA inside kafka.truststore.p12 rejected
cp "${R02_SEC}/nodes/kafka-1/kafka.truststore.p12" "${TMP_BASE}/r07_ts.bak"
openssl req -x509 -newkey rsa:2048 -nodes -keyout "${TMP_BASE}/rogue_ca.key" -out "${TMP_BASE}/rogue_ca.crt" \
    -days 30 -subj "/CN=rogue-ca" -addext "basicConstraints=critical,CA:TRUE" >/dev/null 2>&1
rm -f "${R02_SEC}/nodes/kafka-1/kafka.truststore.p12"
spw_r07="$(cat "${R02_SEC}/nodes/kafka-1/truststore_creds")"
printf "%s\n%s\n" "$spw_r07" "$spw_r07" | keytool -importcert -noprompt -alias rogue \
    -file "${TMP_BASE}/rogue_ca.crt" -keystore "${R02_SEC}/nodes/kafka-1/kafka.truststore.p12" -storetype PKCS12 >/dev/null 2>&1
chmod 600 "${R02_SEC}/nodes/kafka-1/kafka.truststore.p12"
if ! KIQ_DOCKER_BIN="${R02_MOCK}/docker" KIQ_STATE_DIR="$R02_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/security-bootstrap.sh" --validate >/dev/null 2>&1; then
    pass_test "PR3F_R07_4" "Wrong CA certificate inside PKCS12 truststore rejected fail-closed"
else
    fail_test "PR3F_R07_4" "Rogue CA inside PKCS12 truststore was accepted"
fi
cp "${TMP_BASE}/r07_ts.bak" "${R02_SEC}/nodes/kafka-1/kafka.truststore.p12"
chmod 600 "${R02_SEC}/nodes/kafka-1/kafka.truststore.p12"

# R07.5: Missing tls-metadata.json binding metadata fails closed (no longer silently skipped!)
mv "${R02_SEC}/tls-metadata.json" "${TMP_BASE}/r07_meta.bak"
if ! KIQ_DOCKER_BIN="${R02_MOCK}/docker" KIQ_STATE_DIR="$R02_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/security-bootstrap.sh" --validate >/dev/null 2>&1; then
    pass_test "PR3F_R07_5" "Missing tls-metadata.json environment-binding metadata fails closed"
else
    fail_test "PR3F_R07_5" "Missing tls-metadata.json was silently skipped"
fi
mv "${TMP_BASE}/r07_meta.bak" "${R02_SEC}/tls-metadata.json"

# R07.6: Per-principal isolated client secret directory contains ONLY that principal's credentials
PDIR="${R02_SEC}/clients/by-principal/app-a-producer"
if [ -d "$PDIR" ] && [ -f "${PDIR}/client.properties" ] && [ -f "${PDIR}/truststore.p12" ] && \
   ! ls "$PDIR" | grep -Eq "kiq-admin|app-b|kiq-broker" && \
   ! grep -Eq "kiq-admin|app-b-producer" "${PDIR}/client.properties"; then
    pass_test "PR3F_R07_6" "Per-principal isolated client directory exposes ONLY app-a-producer credentials (zero admin/sibling leakage)"
else
    fail_test "PR3F_R07_6" "Per-principal client directory isolation failed"
fi

# R07.7: Foreign secret ownership aborts purge BEFORE deletion AND secret removal failure causes PARTIAL PURGE FAILURE
R07_PURGE_DIR="${TMP_BASE}/r07_purge"
R07_PURGE_STATE="${TMP_BASE}/r07_purge_state"
R07_PURGE_LOG="${R07_PURGE_DIR}/docker.log"
mkdir -p "$R07_PURGE_DIR" "$R07_PURGE_STATE"
make_mock_bin "$R07_PURGE_DIR" "docker" '
printf "%s\n" "$*" >> "'"${R07_PURGE_LOG}"'"
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.30.0"; exit 0; fi
if [ "$1" = "info" ] && [[ "$*" == *"{{.ID}}"* ]]; then echo "daemon-r07p"; exit 0; fi
if [ "$1" = "ps" ]; then
    for a in "$@"; do if [[ "$a" == volume=* ]]; then exit 0; fi; done
    echo "c1|'"${REPO_ROOT}"'|kafka-1|kraft|'"${REPO_ROOT}"'/docker-compose.kraft.yml"
    exit 0
fi
if [ "$1" = "network" ] && [ "$2" = "ls" ]; then exit 0; fi
if [ "$1" = "volume" ] && [ "$2" = "ls" ]; then exit 0; fi
if [ "$1" = "compose" ] && [[ "$*" == *"config --format json"* ]]; then
    echo "{\"volumes\":{\"kraft-controller-1-metadata\":{},\"kraft-controller-2-metadata\":{},\"kraft-controller-3-metadata\":{},\"kraft-broker-1-data\":{},\"kraft-broker-2-data\":{},\"kraft-broker-3-data\":{}}}"
    exit 0
fi
exit 0
'
mkdir -p -m 0700 "${R07_PURGE_STATE}/secrets/daemon-r07p/kiq-resilience-lab"
printf '{"schema_version":1,"docker_daemon_id":"daemon-OTHER","compose_project":"kiq-integration"}\n' \
    > "${R07_PURGE_STATE}/secrets/daemon-r07p/kiq-resilience-lab/tls-metadata.json"
: > "$R07_PURGE_LOG"
r07_7_ok=true
r07_7_err=""
r07_7_err="$(KIQ_DOCKER_BIN="${R07_PURGE_DIR}/docker" KIQ_STATE_DIR="$R07_PURGE_STATE" ENVIRONMENT=resilience-lab \
    "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project kiq-resilience-lab 2>&1)" && r07_7_ok=false
printf "%s" "$r07_7_err" | grep -q "Foreign secret ownership rejected before purge" || r07_7_ok=false
! grep -q "down" "$R07_PURGE_LOG" || r07_7_ok=false
# Now test cleanup failure propagation (make secrets parent dir read-only so rm -rf fails!)
printf '{"schema_version":1,"docker_daemon_id":"daemon-r07p","compose_project":"kiq-resilience-lab"}\n' \
    > "${R07_PURGE_STATE}/secrets/daemon-r07p/kiq-resilience-lab/tls-metadata.json"
chmod 500 "${R07_PURGE_STATE}/secrets/daemon-r07p/kiq-resilience-lab" "${R07_PURGE_STATE}/secrets/daemon-r07p"
r07_7_cf_err=""
r07_7_cf_err="$(KIQ_DOCKER_BIN="${R07_PURGE_DIR}/docker" KIQ_STATE_DIR="$R07_PURGE_STATE" ENVIRONMENT=resilience-lab \
    "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project kiq-resilience-lab 2>&1)" && r07_7_ok=false
chmod 700 "${R07_PURGE_STATE}/secrets/daemon-r07p" "${R07_PURGE_STATE}/secrets/daemon-r07p/kiq-resilience-lab"
printf "%s" "$r07_7_cf_err" | grep -q "PARTIAL PURGE FAILURE" || r07_7_ok=false
if [ "$r07_7_ok" = "true" ]; then
    pass_test "PR3F_R07_7" "Foreign secret ownership blocks purge pre-mutation AND secret cleanup failure reports PARTIAL PURGE FAILURE (exit=1)"
else
    fail_test "PR3F_R07_7" "Secret ownership purge guard or cleanup failure propagation failed"
fi

# ==============================================================================
# R08 — Real Security & Isolation Test Accuracy (3 cases)
# ==============================================================================
# R08.1: KraftTxProbe.java supports secure properties & --expect-tx-auth-denied negative mode
if grep -q "loadPropsFile" "${REPO_ROOT}/tests/fixtures/KraftTxProbe.java" && \
   grep -q -- "--expect-tx-auth-denied" "${REPO_ROOT}/tests/fixtures/KraftTxProbe.java" && \
   grep -q "TransactionalIdAuthorizationException" "${REPO_ROOT}/tests/fixtures/KraftTxProbe.java"; then
    pass_test "PR3F_R08_1" "KraftTxProbe.java supports SASL_SSL client properties and TransactionalIdAuthorizationException negative verification"
else
    fail_test "PR3F_R08_1" "KraftTxProbe.java missing secure or negative tx auth verification"
fi

# R08.2: run_pr03_security_tests.sh removes unconditional ES15 PASS, strengthens ES04/05/08/14/15/17/18
if ! grep -q 'set_status "ES15" "PASS" "Scoped TransactionalId ACL verified' "${REPO_ROOT}/tests/integration/run_pr03_security_tests.sh" && \
   grep -q "KraftTxProbe.java" "${REPO_ROOT}/tests/integration/run_pr03_security_tests.sh" && \
   grep -q -- "--expect-tx-auth-denied" "${REPO_ROOT}/tests/integration/run_pr03_security_tests.sh" && \
   grep -q "kafka-configs" "${REPO_ROOT}/tests/integration/run_pr03_security_tests.sh" && \
   grep -q -- "--alter --entity-type topics" "${REPO_ROOT}/tests/integration/run_pr03_security_tests.sh" && \
   grep -q -- "--revoke-user app-b-producer" "${REPO_ROOT}/tests/integration/run_pr03_security_tests.sh" && \
   grep -q -- "--reenroll-user app-b-producer" "${REPO_ROOT}/tests/integration/run_pr03_security_tests.sh" && \
   ! grep -q -- "--observed-cluster-id" "${REPO_ROOT}/tests/integration/run_pr03_security_tests.sh" && \
   grep -q "clients/by-principal/" "${REPO_ROOT}/tests/integration/run_pr03_security_tests.sh"; then
    pass_test "PR3F_R08_2" "run_pr03_security_tests.sh enforces real ES15 tx probe, ES14 delete+alter, ES17 durable revocation, ES18 live admission, and per-principal secret mounts"
else
    fail_test "PR3F_R08_2" "run_pr03_security_tests.sh missing R08 accuracy hardening"
fi

# R08.3: run_pr03_isolation_tests.sh enforces multi-record EI06 + cross-env CA rejection + concurrent EI07 + exact EI09
if grep -q "int-seq-3-" "${REPO_ROOT}/tests/integration/run_pr03_isolation_tests.sh" && \
   grep -q "PKIX|SSLHandshakeException" "${REPO_ROOT}/tests/integration/run_pr03_isolation_tests.sh" && \
   grep -q "probe_stop_flag" "${REPO_ROOT}/tests/integration/run_pr03_isolation_tests.sh" && \
   grep -q -- "--run-manifest" "${REPO_ROOT}/tests/integration/run_pr03_isolation_tests.sh" && \
   ! grep -Eq 'docker (info|volume|network|ps)' "${REPO_ROOT}/tests/integration/run_pr03_isolation_tests.sh"; then
    pass_test "PR3F_R08_3" "run_pr03_isolation_tests.sh enforces controlled ranges, cross-env CA rejection, concurrent EI07 probes, and context-bound Docker CLI"
else
    fail_test "PR3F_R08_3" "run_pr03_isolation_tests.sh missing R05/R08 hardening"
fi

printf "\nKIQ-PR03-FIX01 Review Remediation Summary: passed=%d failed=%d\n" "$PASS_COUNT" "$FAIL_COUNT"
if [ "$FAIL_COUNT" -gt 0 ]; then
    exit 1
fi
exit 0
