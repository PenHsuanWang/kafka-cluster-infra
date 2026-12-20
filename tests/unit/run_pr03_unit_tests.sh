#!/usr/bin/env bash
# ==============================================================================
# KIQ-PR03 Environment Isolation & Security Unit Regression Tests (EU01-EU30)
#
# Executable unit/regression tests covering all 30 mandatory PR03 cases:
#   EU01-EU12: Environment contract, manifest identity, anti-relabeling,
#              cross-environment project/volume/network/port collision guards
#   EU13-EU14: Verification of PR02 follow-up fixes D01 and D02
#   EU15-EU23: Real OpenSSL TLS certificate validation (invalid, expired, SAN
#              mismatch, key/cert mismatch, CA preservation, missing secrets,
#              unsafe permissions, symlink/traversal rejection, secret redaction)
#   EU24-EU26: Principal policy validation, idempotent ACL/SCRAM bootstrap,
#              and fail-closed secure client config (no PLAINTEXT downgrade)
#   EU27-EU30: Fail-closed lab admission (deny integration, allow verified lab,
#              deny fake/mismatched lab) and isolated single-environment purge
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

PASS_COUNT=0
FAIL_COUNT=0

TMP_BASE="$(mktemp -d "${TMPDIR:-/tmp}/kiq-pr03-unit.XXXXXX")"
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

printf "=== KIQ-PR03 Environment Isolation & Security Unit Tests (EU01-EU30) ===\n"

# ------------------------------------------------------------------------------
# EU01: Default legacy behavior remains compatible when ENVIRONMENT is omitted
# ------------------------------------------------------------------------------
eu01_out="$(env -i PATH="$PATH" HOME="$HOME" bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_load_runtime_config && kiq_validate_config && printf "%s|%s|%s|%s|%s\n" "$KAFKA_RUNTIME" "$ENVIRONMENT" "$KAFKA_SECURITY_MODE" "$COMPOSE_PROJECT_NAME" "$SUBNET"')"
if [ "$eu01_out" = "zookeeper||plaintext|kafka-prod-cluster|172.25.0.0/16" ]; then
    pass_test "EU01" "Omitted ENVIRONMENT preserves legacy PR01/PR02 defaults (zookeeper, plaintext, kafka-prod-cluster)"
else
    fail_test "EU01" "Unexpected default config: '${eu01_out}'"
fi

# ------------------------------------------------------------------------------
# EU02: Valid environment profile resolution across all four axes
# ------------------------------------------------------------------------------
eu02_int="$(env -i PATH="$PATH" HOME="$HOME" ENVIRONMENT=integration PROFILE=performance bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_load_runtime_config && kiq_validate_config && printf "%s|%s|%s|%s|%s|%s|%s\n" "$KAFKA_RUNTIME" "$ENVIRONMENT" "$KAFKA_SECURITY_MODE" "$ENVIRONMENT_FAULT_POLICY" "$COMPOSE_PROJECT_NAME" "$EXTERNAL_KAFKA_1_PORT" "$KAFKA_HEAP_SIZE"')"
eu02_lab="$(env -i PATH="$PATH" HOME="$HOME" ENVIRONMENT=resilience-lab PROFILE=local-dev bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_load_runtime_config && kiq_validate_config && printf "%s|%s|%s|%s|%s|%s|%s\n" "$KAFKA_RUNTIME" "$ENVIRONMENT" "$KAFKA_SECURITY_MODE" "$ENVIRONMENT_FAULT_POLICY" "$COMPOSE_PROJECT_NAME" "$EXTERNAL_KAFKA_1_PORT" "$KAFKA_HEAP_SIZE"')"
if [ "$eu02_int" = "kraft|integration|sasl_ssl|deny|kiq-integration|19092|4G" ] && \
   [ "$eu02_lab" = "kraft|resilience-lab|sasl_ssl|allow_authorized|kiq-resilience-lab|29092|1G" ]; then
    pass_test "EU02" "Environment, runtime, resource profile, and security axes resolve independently and deterministically"
else
    fail_test "EU02" "Unexpected axis resolution (int='${eu02_int}', lab='${eu02_lab}')"
fi

# ------------------------------------------------------------------------------
# EU03: Unknown or path-traversal ENVIRONMENT rejected fail-closed
# ------------------------------------------------------------------------------
eu03_ok=true
for bad_env in prod "../profiles/local-dev" "resilience_lab" "foo/bar"; do
    env -i PATH="$PATH" HOME="$HOME" ENVIRONMENT="$bad_env" bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_load_runtime_config' >/dev/null 2>&1 && eu03_ok=false
done
if [ "$eu03_ok" = "true" ]; then
    pass_test "EU03" "Unknown and path-traversal ENVIRONMENT values rejected fail-closed"
else
    fail_test "EU03" "Invalid ENVIRONMENT value was accepted"
fi

# ------------------------------------------------------------------------------
# EU04: Invalid runtime/security/fault-policy combinations rejected before mutation
# ------------------------------------------------------------------------------
eu04_ok=true
env -i PATH="$PATH" HOME="$HOME" KAFKA_RUNTIME=zookeeper KAFKA_SECURITY_MODE=sasl_ssl bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_load_runtime_config && kiq_validate_config' >/dev/null 2>&1 && eu04_ok=false
env -i PATH="$PATH" HOME="$HOME" KAFKA_RUNTIME=zookeeper ENVIRONMENT=integration bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_load_runtime_config && kiq_validate_config' >/dev/null 2>&1 && eu04_ok=false
env -i PATH="$PATH" HOME="$HOME" KAFKA_RUNTIME=kraft KAFKA_SECURITY_MODE=mtls_invalid bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_load_runtime_config && kiq_validate_config' >/dev/null 2>&1 && eu04_ok=false
env -i PATH="$PATH" HOME="$HOME" ENVIRONMENT=integration ENVIRONMENT_FAULT_POLICY=allow_authorized bash -c '. "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; kiq_load_runtime_config && kiq_validate_config' >/dev/null 2>&1 && eu04_ok=false
if [ "$eu04_ok" = "true" ]; then
    pass_test "EU04" "Invalid runtime/security/fault-policy combinations rejected fail-closed before mutation"
else
    fail_test "EU04" "An invalid runtime/security/policy combination passed validation"
fi

# ------------------------------------------------------------------------------
# EU05-EU08: Persistent environment manifest identity, foreign daemon, foreign Cluster ID, relabeling & downgrade
# ------------------------------------------------------------------------------
ENV_STATE="${TMP_BASE}/env_state"
eu05_id1="$(env -i PATH="$PATH" HOME="$HOME" KIQ_STATE_DIR="$ENV_STATE" ENVIRONMENT=integration bash -c '
    set -euo pipefail
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"
    . "'"${REPO_ROOT}"'/scripts/lib/environment.sh"
    kiq_load_runtime_config && kiq_validate_config
    kiq_env_prepare_manifest "daemon-a" "AbCdEfGhIjKlMnOpQrStUv"
    kiq_env_finalize_manifest "daemon-a" "AbCdEfGhIjKlMnOpQrStUv" "initialized"
    python3 -c "import json,sys; print(json.load(open(sys.argv[1]))[\"environment_id\"])" "$KIQ_ENV_MANIFEST_FILE"
')"
eu05_id2="$(env -i PATH="$PATH" HOME="$HOME" KIQ_STATE_DIR="$ENV_STATE" ENVIRONMENT=integration bash -c '
    set -euo pipefail
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"
    . "'"${REPO_ROOT}"'/scripts/lib/environment.sh"
    kiq_load_runtime_config && kiq_validate_config
    kiq_env_prepare_manifest "daemon-a" "AbCdEfGhIjKlMnOpQrStUv"
    python3 -c "import json,sys; print(json.load(open(sys.argv[1]))[\"environment_id\"])" "$KIQ_ENV_MANIFEST_FILE"
')"
if [ -n "$eu05_id1" ] && [ "$eu05_id1" = "$eu05_id2" ]; then
    pass_test "EU05" "Environment manifest identity (${eu05_id1}) survives repeated resolution unchanged"
else
    fail_test "EU05" "Environment identity drifted (${eu05_id1} vs ${eu05_id2})"
fi

# EU06: Foreign daemon identity rejected
eu06_err=""
if ! eu06_err="$(env -i PATH="$PATH" HOME="$HOME" KIQ_STATE_DIR="$ENV_STATE" ENVIRONMENT=integration bash -c '
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"
    . "'"${REPO_ROOT}"'/scripts/lib/environment.sh"
    kiq_load_runtime_config && kiq_validate_config
    kiq_env_validate_manifest "'"${ENV_STATE}"'/environments/daemon-a/kiq-integration.json" "daemon-FOREIGN" ""
' 2>&1)" && printf "%s" "$eu06_err" | grep -q "foreign daemon identity"; then
    pass_test "EU06" "Foreign Docker daemon identity in environment manifest rejected fail-closed"
else
    fail_test "EU06" "Foreign daemon identity was not rejected"
fi

# EU07: Foreign Cluster ID rejected
eu07_err=""
if ! eu07_err="$(env -i PATH="$PATH" HOME="$HOME" KIQ_STATE_DIR="$ENV_STATE" ENVIRONMENT=integration bash -c '
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"
    . "'"${REPO_ROOT}"'/scripts/lib/environment.sh"
    kiq_load_runtime_config && kiq_validate_config
    kiq_env_validate_manifest "'"${ENV_STATE}"'/environments/daemon-a/kiq-integration.json" "daemon-a" "ZzYyXxWwVvUuTtSsRrQqPp"
' 2>&1)" && printf "%s" "$eu07_err" | grep -q "Foreign Cluster ID rejected"; then
    pass_test "EU07" "Foreign Cluster ID mismatch against environment manifest rejected fail-closed"
else
    fail_test "EU07" "Foreign Cluster ID was not rejected"
fi

# EU08: Relabeling existing integration env as resilience-lab OR downgrading sasl_ssl -> plaintext rejected
eu08_relabel=""
eu08_downgrade=""
eu08_ok=true
eu08_relabel="$(env -i PATH="$PATH" HOME="$HOME" KIQ_STATE_DIR="$ENV_STATE" ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME=kiq-integration bash -c '
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"
    . "'"${REPO_ROOT}"'/scripts/lib/environment.sh"
    kiq_load_runtime_config && kiq_validate_config
    kiq_env_prepare_manifest "daemon-a"
' 2>&1)" && eu08_ok=false
printf "%s" "$eu08_relabel" | grep -q "Environment relabeling rejected" || eu08_ok=false

eu08_downgrade="$(env -i PATH="$PATH" HOME="$HOME" KIQ_STATE_DIR="$ENV_STATE" ENVIRONMENT=integration KAFKA_SECURITY_MODE=plaintext bash -c '
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"
    . "'"${REPO_ROOT}"'/scripts/lib/environment.sh"
    kiq_load_runtime_config && kiq_validate_config
    kiq_env_prepare_manifest "daemon-a"
' 2>&1)" && eu08_ok=false
printf "%s" "$eu08_downgrade" | grep -q "Security downgrade rejected" || eu08_ok=false

if [ "$eu08_ok" = "true" ]; then
    pass_test "EU08" "Relabeling integration->resilience-lab and downgrading sasl_ssl->plaintext both rejected"
else
    fail_test "EU08" "Environment relabeling or security downgrade was allowed"
fi

# ------------------------------------------------------------------------------
# EU09-EU12: Cross-environment project, volume, network overlap, and port conflict guards
# ------------------------------------------------------------------------------
# EU09: Cross-environment project collision (reusing kiq-integration for performance fails)
if ! env -i PATH="$PATH" HOME="$HOME" KIQ_STATE_DIR="$ENV_STATE" ENVIRONMENT=performance COMPOSE_PROJECT_NAME=kiq-integration bash -c '
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"
    . "'"${REPO_ROOT}"'/scripts/lib/environment.sh"
    kiq_load_runtime_config && kiq_validate_config
    kiq_env_prepare_manifest "daemon-a"
' >/dev/null 2>&1; then
    pass_test "EU09" "Cross-environment project collision rejected against existing manifest"
else
    fail_test "EU09" "Cross-environment project collision was allowed"
fi

# EU10: Cross-environment volume collision (foreign-mode/wrong-project volume label rejected by kiq_is_owned_volume)
EU10_DIR="${TMP_BASE}/eu10"
make_mock_bin "$EU10_DIR" "docker" '
if [ "$1" = "volume" ] && [ "$2" = "inspect" ]; then echo "kiq-integration|kraft-broker-1-data|'"${REPO_ROOT}"'|kraft"; exit 0; fi
exit 0
'
if ! KIQ_DOCKER_BIN="${EU10_DIR}/docker" ENVIRONMENT=resilience-lab bash -c '
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"
    kiq_load_runtime_config && kiq_validate_config
    kiq_is_owned_volume "kiq-integration_kraft-broker-1-data"
' >/dev/null 2>&1; then
    pass_test "EU10" "Cross-environment volume ownership collision rejected (resilience-lab cannot claim integration volume)"
else
    fail_test "EU10" "Cross-environment volume was falsely accepted as owned"
fi

# EU11: Overlapping subnet against existing integration manifest rejected
eu11_err=""
if ! eu11_err="$(env -i PATH="$PATH" HOME="$HOME" KIQ_STATE_DIR="$ENV_STATE" ENVIRONMENT=resilience-lab SUBNET="172.27.10.0/24" bash -c '
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"
    . "'"${REPO_ROOT}"'/scripts/lib/environment.sh"
    kiq_load_runtime_config && kiq_validate_config
    kiq_env_check_cross_env_collisions "daemon-a" "$COMPOSE_PROJECT_NAME"
' 2>&1)" && printf "%s" "$eu11_err" | grep -q "Cross-environment subnet overlap"; then
    pass_test "EU11" "Cross-environment overlapping subnet (172.27.10.0/24 vs 172.27.0.0/16) rejected"
else
    fail_test "EU11" "Overlapping cross-environment subnet was not rejected"
fi

# EU12: Published port conflict against existing integration manifest rejected
eu12_err=""
if ! eu12_err="$(env -i PATH="$PATH" HOME="$HOME" KIQ_STATE_DIR="$ENV_STATE" ENVIRONMENT=resilience-lab EXTERNAL_KAFKA_1_PORT=19092 bash -c '
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"
    . "'"${REPO_ROOT}"'/scripts/lib/environment.sh"
    kiq_load_runtime_config && kiq_validate_config
    kiq_env_check_cross_env_collisions "daemon-a" "$COMPOSE_PROJECT_NAME"
' 2>&1)" && printf "%s" "$eu12_err" | grep -q "Cross-environment published port conflict"; then
    pass_test "EU12" "Cross-environment published port collision (19092) rejected"
else
    fail_test "EU12" "Published port conflict across environments was not rejected"
fi

# ------------------------------------------------------------------------------
# EU13 & EU14: Verify PR02 follow-up fixes D01 (independent concurrency logs) & D02 (exact reason)
# ------------------------------------------------------------------------------
if grep -q 'F01_LOG_A=' "${REPO_ROOT}/tests/unit/run_kraft_review_fix02_tests.sh" && \
   grep -q 'F01_LOG_B=' "${REPO_ROOT}/tests/unit/run_kraft_review_fix02_tests.sh" && \
   grep -q 'RT=kraft .*(up -d|stop|down|volume rm)' "${REPO_ROOT}/tests/unit/run_kraft_review_fix02_tests.sh" && \
   grep -q 'RT=zookeeper .*(up -d|stop|down|volume rm)' "${REPO_ROOT}/tests/unit/run_kraft_review_fix02_tests.sh"; then
    pass_test "EU13" "D01 verified: KRF2_F01_1 retains independent Direction A/B logs and asserts zero mutation on both"
else
    fail_test "EU13" "D01 independent concurrency evidence verification failed"
fi

if grep -q 'out_zk_down.*Cross-mode' "${REPO_ROOT}/tests/unit/run_kraft_review_fix02_tests.sh" && \
   grep -q 'out_zk_purge.*Cross-mode' "${REPO_ROOT}/tests/unit/run_kraft_review_fix02_tests.sh" && \
   grep -q 'out_kr_down.*Cross-mode' "${REPO_ROOT}/tests/unit/run_kraft_review_fix02_tests.sh" && \
   grep -q 'out_kr_purge.*Cross-mode' "${REPO_ROOT}/tests/unit/run_kraft_review_fix02_tests.sh"; then
    pass_test "EU14" "D02 verified: KRF2_F01_2 asserts exact Cross-mode rejection reason on all 4 operations"
else
    fail_test "EU14" "D02 exact cross-mode rejection verification failed"
fi

# ------------------------------------------------------------------------------
# EU15-EU23: Real OpenSSL Certificate Lifecycle, Permissions, Symlinks & Redaction
# ------------------------------------------------------------------------------
SEC_STATE="${TMP_BASE}/sec_state"
SEC_MOCK="${TMP_BASE}/sec_mock"
make_mock_bin "$SEC_MOCK" "docker" '
if [ "$1" = "info" ] && [[ "$*" == *"{{.ID}}"* ]]; then echo "daemon-sec"; exit 0; fi
exit 0
'

# Bootstrap real TLS material via security-bootstrap.sh --init
if ! KIQ_DOCKER_BIN="${SEC_MOCK}/docker" KIQ_STATE_DIR="$SEC_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/security-bootstrap.sh" --init >/dev/null 2>&1; then
    fail_test "EU15" "Initial security-bootstrap.sh --init failed unexpectedly"
fi

SEC_DIR="${SEC_STATE}/secrets/daemon-sec/kiq-integration"
CA_FP_BEFORE="$(openssl x509 -in "${SEC_DIR}/ca/ca.crt" -noout -fingerprint -sha256)"

# EU19: Re-running --init does NOT silently regenerate established CA
KIQ_DOCKER_BIN="${SEC_MOCK}/docker" KIQ_STATE_DIR="$SEC_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/security-bootstrap.sh" --init >/dev/null 2>&1
CA_FP_AFTER="$(openssl x509 -in "${SEC_DIR}/ca/ca.crt" -noout -fingerprint -sha256)"
if [ "$CA_FP_BEFORE" = "$CA_FP_AFTER" ]; then
    pass_test "EU19" "Existing CA certificate fingerprint preserved across repeated --init (never silently regenerated)"
else
    fail_test "EU19" "CA certificate was regenerated silently"
fi

# EU15: Invalid / untrusted certificate rejected
cp "${SEC_DIR}/nodes/kafka-1/kafka-1.crt" "${TMP_BASE}/kafka-1.crt.bak"
printf "NOT A VALID CERTIFICATE\n" > "${SEC_DIR}/nodes/kafka-1/kafka-1.crt"
chmod 600 "${SEC_DIR}/nodes/kafka-1/kafka-1.crt"
if ! KIQ_DOCKER_BIN="${SEC_MOCK}/docker" KIQ_STATE_DIR="$SEC_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/security-bootstrap.sh" --validate >/dev/null 2>&1; then
    pass_test "EU15" "Invalid/corrupt certificate rejected fail-closed by security validation"
else
    fail_test "EU15" "Invalid certificate was accepted"
fi
cp "${TMP_BASE}/kafka-1.crt.bak" "${SEC_DIR}/nodes/kafka-1/kafka-1.crt"
chmod 600 "${SEC_DIR}/nodes/kafka-1/kafka-1.crt"

# EU16: Expired / below-minimum-lifetime certificate rejected (request KIQ_TLS_MIN_VALID_DAYS=9999 vs 365d cert)
if ! KIQ_DOCKER_BIN="${SEC_MOCK}/docker" KIQ_STATE_DIR="$SEC_STATE" ENVIRONMENT=integration \
    KIQ_TLS_MIN_VALID_DAYS=9999 "${REPO_ROOT}/scripts/security-bootstrap.sh" --validate >/dev/null 2>&1; then
    pass_test "EU16" "Certificate expiring within KIQ_TLS_MIN_VALID_DAYS threshold rejected fail-closed"
else
    fail_test "EU16" "Expired/expiring certificate was accepted"
fi

# EU17: SAN mismatch rejected (broker 1 external hostname changed to host not present in cert SANs)
if ! KIQ_DOCKER_BIN="${SEC_MOCK}/docker" KIQ_STATE_DIR="$SEC_STATE" ENVIRONMENT=integration \
    EXTERNAL_KAFKA_1_HOST="unlisted.external.example" \
    "${REPO_ROOT}/scripts/security-bootstrap.sh" --validate >/dev/null 2>&1; then
    pass_test "EU17" "Certificate SAN mismatch against EXTERNAL_KAFKA_1_HOST rejected fail-closed"
else
    fail_test "EU17" "Certificate SAN mismatch was accepted"
fi

# EU18: Certificate / private key mismatch rejected (swap kafka-2 key into kafka-1)
cp "${SEC_DIR}/nodes/kafka-1/kafka-1.key" "${TMP_BASE}/kafka-1.key.bak"
cp "${SEC_DIR}/nodes/kafka-2/kafka-2.key" "${SEC_DIR}/nodes/kafka-1/kafka-1.key"
chmod 600 "${SEC_DIR}/nodes/kafka-1/kafka-1.key"
if ! KIQ_DOCKER_BIN="${SEC_MOCK}/docker" KIQ_STATE_DIR="$SEC_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/security-bootstrap.sh" --validate >/dev/null 2>&1; then
    pass_test "EU18" "Certificate and private key mismatch rejected fail-closed"
else
    fail_test "EU18" "Certificate/private-key mismatch was accepted"
fi
cp "${TMP_BASE}/kafka-1.key.bak" "${SEC_DIR}/nodes/kafka-1/kafka-1.key"
chmod 600 "${SEC_DIR}/nodes/kafka-1/kafka-1.key"

# EU20: Missing secret file fails closed
mv "${SEC_DIR}/nodes/kafka-1/keystore_creds" "${TMP_BASE}/keystore_creds.bak"
if ! KIQ_DOCKER_BIN="${SEC_MOCK}/docker" KIQ_STATE_DIR="$SEC_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/security-bootstrap.sh" --validate >/dev/null 2>&1; then
    pass_test "EU20" "Missing required secret file fails closed"
else
    fail_test "EU20" "Missing secret file was ignored"
fi
mv "${TMP_BASE}/keystore_creds.bak" "${SEC_DIR}/nodes/kafka-1/keystore_creds"

# EU21: Unsafe world-readable permissions (0644) on secret file rejected
chmod 644 "${SEC_DIR}/nodes/kafka-1/kafka-1.key"
if ! KIQ_DOCKER_BIN="${SEC_MOCK}/docker" KIQ_STATE_DIR="$SEC_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/security-bootstrap.sh" --validate >/dev/null 2>&1; then
    pass_test "EU21" "Unsafe world-readable permissions (0644) on private key rejected fail-closed"
else
    fail_test "EU21" "Unsafe secret file permissions were accepted"
fi
chmod 600 "${SEC_DIR}/nodes/kafka-1/kafka-1.key"

# EU22: Symlink & path traversal secret path misuse rejected
eu22_ok=true
ln -s /etc/hosts "${TMP_BASE}/sym_secret"
bash -c '. "'"${REPO_ROOT}"'/scripts/lib/security.sh"; kiq_sec_assert_safe_path "'"${TMP_BASE}"'/sym_secret" "'"${TMP_BASE}"'"' >/dev/null 2>&1 && eu22_ok=false
bash -c '. "'"${REPO_ROOT}"'/scripts/lib/security.sh"; kiq_sec_assert_safe_path "'"${TMP_BASE}"'/../etc/passwd" "'"${TMP_BASE}"'"' >/dev/null 2>&1 && eu22_ok=false
if [ "$eu22_ok" = "true" ]; then
    pass_test "EU22" "Symlink and path-traversal secret paths rejected fail-closed"
else
    fail_test "EU22" "Symlink or path-traversal secret path was allowed"
fi

# EU23: Redacted diagnostics contain ZERO synthetic secret values
synthetic_pw="SYNTHETIC_SECRET_VALUE_98765"
redacted_out="$(printf 'sasl.jaas.config=... password="%s" user_admin="%s";\nssl.keystore.password=%s\n-----BEGIN PRIVATE KEY-----\nMIIE_FAKE_KEY_BODY\n-----END PRIVATE KEY-----\n' "$synthetic_pw" "$synthetic_pw" "$synthetic_pw" | bash -c '. "'"${REPO_ROOT}"'/scripts/lib/security.sh"; kiq_sec_redact_stream')"
if ! printf "%s" "$redacted_out" | grep -q "$synthetic_pw" && \
   ! printf "%s" "$redacted_out" | grep -q "MIIE_FAKE_KEY_BODY" && \
   printf "%s" "$redacted_out" | grep -q "\[REDACTED\]"; then
    pass_test "EU23" "Redacted diagnostics strip passwords, JAAS credentials, and PEM keys cleanly"
else
    fail_test "EU23" "Secret leaked through diagnostic redaction"
fi

# ------------------------------------------------------------------------------
# EU24: Invalid principal, overlapping namespace prefix, or super_user escalation rejected
# ------------------------------------------------------------------------------
eu24_ok=true
BAD_POL_1="${TMP_BASE}/bad_pol_overlap.yml"
cat > "$BAD_POL_1" <<'EOF'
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
    topic_prefix: app.
    consumer_group_prefix: app-a.
    transactional_id_prefix: app-a.
  app-b:
    topic_prefix: app.sub.
    consumer_group_prefix: app-b.
    transactional_id_prefix: app-b.
EOF
bash -c '. "'"${REPO_ROOT}"'/scripts/lib/security.sh"; kiq_sec_parse_principals_policy "'"${BAD_POL_1}"'"' >/dev/null 2>&1 && eu24_ok=false

BAD_POL_2="${TMP_BASE}/bad_pol_su.yml"
cat > "$BAD_POL_2" <<'EOF'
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
    super_user: true
    topic_prefix: app-a.
    consumer_group_prefix: app-a.
    transactional_id_prefix: app-a.
EOF
bash -c '. "'"${REPO_ROOT}"'/scripts/lib/security.sh"; kiq_sec_parse_principals_policy "'"${BAD_POL_2}"'"' >/dev/null 2>&1 && eu24_ok=false

if [ "$eu24_ok" = "true" ]; then
    pass_test "EU24" "Overlapping namespace prefixes and application super_user escalation rejected"
else
    fail_test "EU24" "Invalid principals policy was accepted"
fi

# ------------------------------------------------------------------------------
# EU25: ACL & SCRAM provisioning is idempotent (never overwrites existing SCRAM user)
# ------------------------------------------------------------------------------
EU25_DIR="${TMP_BASE}/eu25"
EU25_LOG="${EU25_DIR}/docker.log"
mkdir -p "$EU25_DIR"
: > "${EU25_DIR}/users.txt"
: > "${EU25_DIR}/acls.txt"
make_mock_bin "$EU25_DIR" "docker" '
printf "%s\n" "$*" >> "'"${EU25_LOG}"'"
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.30.0"; exit 0; fi
if [ "$1" = "info" ] && [[ "$*" == *"{{.ID}}"* ]]; then echo "daemon-sec"; exit 0; fi
if [ "$1" = "ps" ]; then
    echo "c1|'"${REPO_ROOT}"'|kafka-1|kraft|'"${REPO_ROOT}"'/docker-compose.kraft.yml"
    exit 0
fi
if [ "$1" = "volume" ] && [ "$2" = "ls" ]; then exit 0; fi
if [ "$1" = "compose" ]; then
    case "$*" in
        *"kafka-configs"*"--describe"*"--entity-type users"*)
            while IFS= read -r u; do
                [ -z "$u" ] && continue
                printf "SCRAM credential configs for user-principal \x27%s\x27 are SCRAM-SHA-512=iterations=8192\n" "$u"
            done < "'"${EU25_DIR}"'/users.txt"
            exit 0 ;;
        *"kafka-configs"*"--alter"*)
            cat >/dev/null || true
            u="$(printf "%s\n" "$@" | awk "\$0==\"--entity-name\"{getline; print; exit}")"
            grep -qx "$u" "'"${EU25_DIR}"'/users.txt" || printf "%s\n" "$u" >> "'"${EU25_DIR}"'/users.txt"
            exit 0 ;;
        *"kafka-acls"*"--list"*)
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
'\'' "'"${EU25_DIR}"'/acls.txt"
            exit 0 ;;
        *"kafka-acls"*"--add"*)
            python3 -c '\''
import sys
args = sys.argv[2:]
acl_file = sys.argv[1]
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
if row not in lines: lines.append(row)
with open(acl_file, "w") as f:
    for l in lines: f.write(l + "\n")
'\'' "'"${EU25_DIR}"'/acls.txt" "$@"
            exit 0 ;;
    esac
fi
exit 0
'
: > "$EU25_LOG"
eu25_ok=true
KIQ_DOCKER_BIN="${EU25_DIR}/docker" KIQ_STATE_DIR="$SEC_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --apply >/dev/null 2>&1 || eu25_ok=false
alters_run1="$(grep -c "kafka-configs .*--alter" "$EU25_LOG" || true)"
: > "$EU25_LOG"
KIQ_DOCKER_BIN="${EU25_DIR}/docker" KIQ_STATE_DIR="$SEC_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --apply >/dev/null 2>&1 || eu25_ok=false
alters_run2="$(grep -c "kafka-configs .*--alter" "$EU25_LOG" || true)"
if [ "$eu25_ok" = "true" ] && [ "$alters_run1" -eq 7 ] && [ "$alters_run2" -eq 0 ]; then
    pass_test "EU25" "ACL/SCRAM provisioning is idempotent (run1 alters=7, run2 alters=0 — never overwrites existing credentials)"
else
    fail_test "EU25" "ACL/SCRAM idempotency check failed (ok=${eu25_ok}, r1=${alters_run1}, r2=${alters_run2})"
fi

# ------------------------------------------------------------------------------
# EU26: Missing secure client properties cannot downgrade to PLAINTEXT
# ------------------------------------------------------------------------------
eu26_ok=true
EMPTY_SEC_STATE="${TMP_BASE}/empty_sec_state"
# 1. External readiness probe in sasl_ssl without --command-config must fail closed (exit 2)
eu26_r1=0
KIQ_DOCKER_BIN="${SEC_MOCK}/docker" KIQ_STATE_DIR="$EMPTY_SEC_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/readiness-probe.sh" --mode external --expected-cluster-id "AbCdEfGhIjKlMnOpQrStUv" \
    --bootstrap-servers "localhost:19092" >/dev/null 2>&1 || eu26_r1=$?
[ "$eu26_r1" -eq 2 ] || eu26_ok=false
# 2. Internal health check in sasl_ssl with missing secrets must fail closed (UNKNOWN exit 2)
eu26_r2=0
KIQ_DOCKER_BIN="${EU25_DIR}/docker" KIQ_STATE_DIR="$EMPTY_SEC_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/health-check.sh" --json >/dev/null 2>&1 || eu26_r2=$?
[ "$eu26_r2" -eq 2 ] || eu26_ok=false
if [ "$eu26_ok" = "true" ]; then
    pass_test "EU26" "Missing secure client properties fail closed (no silent PLAINTEXT downgrade)"
else
    fail_test "EU26" "Missing secure client properties failed to block (r1=${eu26_r1}, r2=${eu26_r2})"
fi

# ------------------------------------------------------------------------------
# EU27-EU29: Fail-closed lab admission (deny integration, allow verified lab, deny fake/mismatched lab)
# ------------------------------------------------------------------------------
ADM_DIR="${TMP_BASE}/adm"
ADM_STATE="${TMP_BASE}/adm_state"
make_mock_bin "$ADM_DIR" "docker" '
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.30.0"; exit 0; fi
if [ "$1" = "info" ] && [[ "$*" == *"{{.ID}}"* ]]; then echo "daemon-adm"; exit 0; fi
if [ "$1" = "ps" ]; then
    echo "c1|'"${REPO_ROOT}"'|kafka-controller-1|kraft|'"${REPO_ROOT}"'/docker-compose.kraft.yml"
    exit 0
fi
if [ "$1" = "volume" ] && [ "$2" = "ls" ]; then exit 0; fi
if [ "$1" = "compose" ] && [[ "$*" == *"kafka-metadata-quorum"* ]] && [[ "$*" == *"--status"* ]]; then
    echo "ClusterId:              LabClusterId1234567890"
    echo "LeaderId:               101"
    echo "CurrentVoters:          [{\"id\": 101}, {\"id\": 102}, {\"id\": 103}]"
    exit 0
fi
exit 0
'
# Seed verified integration AND resilience-lab manifests
env -i PATH="$PATH" HOME="$HOME" KIQ_STATE_DIR="$ADM_STATE" ENVIRONMENT=integration bash -c '
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; . "'"${REPO_ROOT}"'/scripts/lib/environment.sh"
    kiq_load_runtime_config && kiq_validate_config
    kiq_env_prepare_manifest "daemon-adm" "IntClusterId1234567890"
    kiq_env_finalize_manifest "daemon-adm" "IntClusterId1234567890" "initialized"
'
env -i PATH="$PATH" HOME="$HOME" KIQ_STATE_DIR="$ADM_STATE" ENVIRONMENT=resilience-lab bash -c '
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; . "'"${REPO_ROOT}"'/scripts/lib/environment.sh"
    kiq_load_runtime_config && kiq_validate_config
    kiq_env_prepare_manifest "daemon-adm" "LabClusterId1234567890"
    kiq_env_finalize_manifest "daemon-adm" "LabClusterId1234567890" "initialized"
'

# EU27: Integration environment ALWAYS denies fault admission (even with auth token & LAB=true)
eu27_rc=0; eu27_out=""
eu27_out="$(LAB=true KIQ_DOCKER_BIN="${ADM_DIR}/docker" KIQ_STATE_DIR="$ADM_STATE" ENVIRONMENT=integration \
    "${REPO_ROOT}/scripts/environment-admission.sh" --operation broker_stop \
    --observed-cluster-id "IntClusterId1234567890" \
    --authorize-lab "kiq-integration:IntClusterId1234567890" --json 2>&1)" || eu27_rc=$?
if [ "$eu27_rc" -eq 1 ] && printf "%s" "$eu27_out" | grep -q '"decision": "DENY"'; then
    pass_test "EU27" "Integration environment denies fault admission even with explicit token and LAB=true"
else
    fail_test "EU27" "Integration environment did not deny admission (rc=${eu27_rc})"
fi

# EU28: Valid verified resilience-lab with exact authorization token is ALLOWed
eu28_rc=0; eu28_out=""
eu28_out="$(KIQ_DOCKER_BIN="${ADM_DIR}/docker" KIQ_STATE_DIR="$ADM_STATE" ENVIRONMENT=resilience-lab \
    "${REPO_ROOT}/scripts/environment-admission.sh" --operation broker_stop \
    --observed-cluster-id "LabClusterId1234567890" \
    --authorize-lab "kiq-resilience-lab:LabClusterId1234567890" --json 2>&1)" || eu28_rc=$?
if [ "$eu28_rc" -eq 0 ] && printf "%s" "$eu28_out" | grep -q '"decision": "ALLOW"'; then
    pass_test "EU28" "Verified resilience-lab identity with matching daemon, Cluster ID, and operator auth returns ALLOW"
else
    fail_test "EU28" "Valid resilience-lab admission failed (rc=${eu28_rc})"
fi

# EU29: Fake / mismatched lab identity (missing auth, wrong Cluster ID, or relabeled integration project) DENIED
eu29_ok=true
KIQ_DOCKER_BIN="${ADM_DIR}/docker" KIQ_STATE_DIR="$ADM_STATE" ENVIRONMENT=resilience-lab \
    "${REPO_ROOT}/scripts/environment-admission.sh" --operation broker_stop \
    --observed-cluster-id "LabClusterId1234567890" --json >/dev/null 2>&1 && eu29_ok=false
KIQ_DOCKER_BIN="${ADM_DIR}/docker" KIQ_STATE_DIR="$ADM_STATE" ENVIRONMENT=resilience-lab \
    "${REPO_ROOT}/scripts/environment-admission.sh" --operation broker_stop \
    --observed-cluster-id "WrongClusterId12345678" \
    --authorize-lab "kiq-resilience-lab:LabClusterId1234567890" --json >/dev/null 2>&1 && eu29_ok=false
KIQ_DOCKER_BIN="${ADM_DIR}/docker" KIQ_STATE_DIR="$ADM_STATE" ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME=kiq-integration \
    "${REPO_ROOT}/scripts/environment-admission.sh" --operation broker_stop \
    --observed-cluster-id "IntClusterId1234567890" \
    --authorize-lab "kiq-integration:IntClusterId1234567890" --json >/dev/null 2>&1 && eu29_ok=false
if [ "$eu29_ok" = "true" ]; then
    pass_test "EU29" "Missing auth, wrong Cluster ID, and relabeled integration project all denied by lab admission"
else
    fail_test "EU29" "Fake or mismatched lab identity was admitted"
fi

# ------------------------------------------------------------------------------
# EU30: Guarded purge of resilience-lab leaves sibling integration volumes, manifest, and secrets intact
# ------------------------------------------------------------------------------
EU30_DIR="${TMP_BASE}/eu30"
EU30_STATE="${TMP_BASE}/eu30_state"
EU30_LOG="${EU30_DIR}/docker.log"
mkdir -p "$EU30_DIR" "$EU30_STATE"
make_mock_bin "$EU30_DIR" "docker" '
printf "%s\n" "$*" >> "'"${EU30_LOG}"'"
if [ "$1" = "compose" ] && [ "$2" = "version" ]; then echo "2.30.0"; exit 0; fi
if [ "$1" = "info" ] && [[ "$*" == *"{{.ID}}"* ]]; then echo "daemon-eu30"; exit 0; fi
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
if [ "$1" = "volume" ] && [ "$2" = "ls" ]; then
    echo "kiq-resilience-lab_kraft-broker-1-data"
    echo "kiq-integration_kraft-broker-1-data"
    exit 0
fi
if [ "$1" = "volume" ] && [ "$2" = "inspect" ]; then
    vol="${@: -1}"
    fmt="$4"
    if [[ "$vol" == kiq-resilience-lab_* ]]; then
        [[ "$fmt" == *"|"* ]] && echo "kiq-resilience-lab|kraft-broker-1-data|'"${REPO_ROOT}"'|kraft" || echo "'"${REPO_ROOT}"'"
    else
        [[ "$fmt" == *"|"* ]] && echo "kiq-integration|kraft-broker-1-data|'"${REPO_ROOT}"'|kraft" || echo "'"${REPO_ROOT}"'"
    fi
    exit 0
fi
exit 0
'

# Seed manifests & secret dirs for BOTH integration and resilience-lab
env -i PATH="$PATH" HOME="$HOME" KIQ_STATE_DIR="$EU30_STATE" ENVIRONMENT=integration bash -c '
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; . "'"${REPO_ROOT}"'/scripts/lib/environment.sh"
    kiq_load_runtime_config && kiq_validate_config
    kiq_env_prepare_manifest "daemon-eu30" "IntCid1234567890123456"
    kiq_env_finalize_manifest "daemon-eu30" "IntCid1234567890123456" "initialized"
'
env -i PATH="$PATH" HOME="$HOME" KIQ_STATE_DIR="$EU30_STATE" ENVIRONMENT=resilience-lab bash -c '
    . "'"${REPO_ROOT}"'/scripts/lib/runtime.sh"; . "'"${REPO_ROOT}"'/scripts/lib/environment.sh"
    kiq_load_runtime_config && kiq_validate_config
    kiq_env_prepare_manifest "daemon-eu30" "LabCid1234567890123456"
    kiq_env_finalize_manifest "daemon-eu30" "LabCid1234567890123456" "initialized"
'
mkdir -p -m 0700 "${EU30_STATE}/secrets/daemon-eu30/kiq-integration" "${EU30_STATE}/secrets/daemon-eu30/kiq-resilience-lab"
touch "${EU30_STATE}/secrets/daemon-eu30/kiq-integration/sentinel" "${EU30_STATE}/secrets/daemon-eu30/kiq-resilience-lab/sentinel"

: > "$EU30_LOG"
if KIQ_DOCKER_BIN="${EU30_DIR}/docker" KIQ_STATE_DIR="$EU30_STATE" ENVIRONMENT=resilience-lab \
    "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "kiq-resilience-lab" >/dev/null 2>&1 && \
   grep -q "volume rm kiq-resilience-lab_kraft-broker-1-data" "$EU30_LOG" && \
   ! grep -q "volume rm kiq-integration" "$EU30_LOG" && \
   [ ! -e "${EU30_STATE}/environments/daemon-eu30/kiq-resilience-lab.json" ] && \
   [ ! -e "${EU30_STATE}/secrets/daemon-eu30/kiq-resilience-lab" ] && \
   [ -f "${EU30_STATE}/environments/daemon-eu30/kiq-integration.json" ] && \
   [ -f "${EU30_STATE}/secrets/daemon-eu30/kiq-integration/sentinel" ]; then
    pass_test "EU30" "Guarded resilience-lab purge removes only lab resources while preserving integration volumes, manifest, and secrets"
else
    fail_test "EU30" "Single-environment purge failed or affected sibling integration environment"
fi

printf "\nKIQ-PR03 Environment Isolation & Security Unit Summary: passed=%d failed=%d\n" "$PASS_COUNT" "$FAIL_COUNT"
if [ "$FAIL_COUNT" -gt 0 ]; then
    exit 1
fi
exit 0
