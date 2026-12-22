#!/usr/bin/env bash
# ==============================================================================
# KIQ-PR03 Real Docker TLS / SASL_SSL / SCRAM / ACL Security Qualification
# (T4: ES01-ES18 + FIX01 R05, R08)
#
# Executes positive and negative live security protocol tests against a
# strictly disposable secure KRaft environment:
#   ES01 - Authenticated mTLS controller quorum healthy
#   ES02 - All 3 brokers register via secure communication
#   ES03 - Valid TLS CA and hostname succeed (positive client context baseline)
#   ES04 - Untrusted CA rejected with specific TLS certificate trust error
#   ES05 - Wrong hostname rejected with specific HTTPS hostname mismatch error
#   ES06 - Valid SCRAM-SHA-512 credentials succeed
#   ES07 - Wrong SCRAM password rejected (SaslAuthenticationException)
#   ES08 - Unauthenticated PLAINTEXT client rejected (Kafka protocol/TLS rejection,
#          distinguished from Docker/image/CLI execution errors)
#   ES09 - Producer A writes authorized app-a. topic
#   ES10 - Producer A rejected writing app-b. topic (TopicAuthorizationException)
#   ES11 - Consumer A reads authorized app-a. topic & app-a. group
#   ES12 - Consumer A rejected reading app-b. topic
#   ES13 - Consumer A rejected using unauthorized app-b. group
#   ES14 - Application principal denied BOTH unauthorized topic deletion AND
#          unauthorized topic configuration alteration
#   ES15 - Real transactional isolation via KraftTxProbe.java (authorized app-a.
#          tx committed/aborted visibility + unauthorized app-b. tx denied)
#   ES16 - Secure health, readiness, topic management, and exact ACL verification
#   ES17 - Restart preserves Cluster ID & CA fingerprint AND durable SCRAM
#          revocation survives bootstrap/restart until explicit re-enrollment
#   ES18 - Live lab admission (WITHOUT bypassing live Cluster ID query) allows
#          verified authorized lab and denies relabeled integration
#
# Disposable Ownership & Safety Guarantees (R05):
#   - Rejects pre-existing containers, networks, volumes, manifests, identities,
#     or secret directories (never adopts existing projects even with IT_RUN_ID).
#   - Creates daemon+project-bound run ownership manifest BEFORE mutation.
#   - Tracks SEC_ATTEMPTED BEFORE start-cluster.sh so partial startup failures
#     still capture diagnostics and execute run-owned cleanup.
#   - Propagates cleanup failures (never || true) and preserves residual evidence.
#   - Mounts ONLY isolated per-principal client secret directories (R07).
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
# shellcheck source=scripts/lib/runtime.sh
. "${REPO_ROOT}/scripts/lib/runtime.sh"
# shellcheck source=scripts/lib/kraft-storage.sh
. "${REPO_ROOT}/scripts/lib/kraft-storage.sh"
# shellcheck source=scripts/lib/environment.sh
. "${REPO_ROOT}/scripts/lib/environment.sh"
# shellcheck source=scripts/lib/security.sh
. "${REPO_ROOT}/scripts/lib/security.sh"

REQUIRED_TEST_IDS="ES01 ES02 ES03 ES04 ES05 ES06 ES07 ES08 ES09 ES10 ES11 ES12 ES13 ES14 ES15 ES16 ES17 ES18"
LEDGER_FILE="$(mktemp "${TMPDIR:-/tmp}/kiq-pr03-es-ledger.XXXXXX")"
FINALIZED=false
SIGNAL_CAUGHT=""
CLEANUP_FAILED=false
CLIENT_TIMEOUT=45

# Initialize runtime context once (R05)
KAFKA_RUNTIME=kraft ENVIRONMENT=resilience-lab kiq_load_runtime_config
kiq_validate_config
kiq_detect_compose_cmd || true

RUN_RAND="$(python3 -c 'import secrets; print(secrets.token_hex(4))' 2>/dev/null || printf "%04x%04x" "$RANDOM" "$RANDOM")"
RUN_ID="${IT_RUN_ID:-$(date -u +%Y%m%d%H%M%S)-$$-${RUN_RAND}}"
if ! [[ "$RUN_ID" =~ ^[a-zA-Z0-9._-]{6,64}$ ]]; then
    kiq_log_err "Invalid IT_RUN_ID format: '${RUN_ID}'"
    rm -f "$LEDGER_FILE"
    exit 2
fi
SEC_PROJECT="kiq-pr03-sec-${RUN_ID}"
SEC_ATTEMPTED=false
SEC_PURGED=false
SEC_MANIFEST_CREATED=false
DAEMON_ID=""
SEC_RUN_MANIFEST=""
MANIFEST_DIR="${KIQ_STATE_DIR:-${HOME}/.kiq}/runs"
NEG_TMP=""

set_status() {
    local tid="$1" status="$2" detail="$3"
    detail="$(printf "%s" "$detail" | tr '\t\r\n' '   ')"
    if [ -f "$LEDGER_FILE" ]; then
        awk -F'\t' -v id="$tid" '$1 != id' "$LEDGER_FILE" > "${LEDGER_FILE}.tmp" && mv "${LEDGER_FILE}.tmp" "$LEDGER_FILE"
    fi
    printf "%s\t%s\t%s\n" "$tid" "$status" "$detail" >> "$LEDGER_FILE"
    printf "[%-7s] %s — %s\n" "$status" "$tid" "$detail"
}

has_status() {
    [ -f "$LEDGER_FILE" ] && awk -F'\t' -v id="$1" '$1 == id {found=1; exit} END {exit found ? 0 : 1}' "$LEDGER_FILE"
}

check_disposable_project_clean() {
    local proj="$1" did="$2" run_manifest="$3"
    if [ -e "$run_manifest" ] || [ -L "$run_manifest" ]; then
        kiq_log_err "Disposable run ownership collision: run manifest already exists (${run_manifest})"
        return 1
    fi
    local existing_c="" existing_v="" existing_n=""
    existing_c="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" ps -a --filter "label=com.docker.compose.project=${proj}" --format '{{.ID}}' 2>&1)" || return 1
    [ -z "$existing_c" ] || { kiq_log_err "Pre-existing containers detected for '${proj}'; refusing adoption"; return 1; }
    existing_v="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" volume ls --filter "label=com.docker.compose.project=${proj}" --format '{{.Name}}' 2>&1)" || return 1
    [ -z "$existing_v" ] || { kiq_log_err "Pre-existing volumes detected for '${proj}'; refusing adoption"; return 1; }
    existing_n="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" network ls --filter "name=^${proj}_kafka-network$" --format '{{.Name}}' 2>&1)" || return 1
    if printf "%s\n" "$existing_n" | grep -qx "${proj}_kafka-network"; then
        kiq_log_err "Pre-existing network detected for '${proj}'; refusing adoption"
        return 1
    fi
    local env_m kraft_i sec_d
    env_m="$(kiq_env_manifest_file "$did" "$proj")"
    kraft_i="$(kiq_kraft_identity_file "$did" "$proj")"
    sec_d="$(kiq_sec_env_secrets_dir "$did" "$proj")"
    if [ -e "$env_m" ] || [ -L "$env_m" ] || [ -e "$kraft_i" ] || [ -L "$kraft_i" ] || [ -e "$sec_d" ] || [ -L "$sec_d" ]; then
        kiq_log_err "Pre-existing state detected for '${proj}' (manifest/identity/secrets); refusing adoption"
        return 1
    fi
    return 0
}

write_disposable_run_manifest() {
    local manifest_path="$1" proj="$2" did="$3"
    kiq_write_run_manifest "$manifest_path" "$RUN_ID" "$proj" "$did" "kraft"
}

finalize_run() {
    local exit_code=$?
    if [ "${BASH_SUBSHELL:-0}" -gt 0 ] || [ "$FINALIZED" = "true" ]; then
        return 0
    fi
    FINALIZED=true
    trap - EXIT INT TERM
    set +e

    [ -n "$NEG_TMP" ] && [ -d "$NEG_TMP" ] && rm -rf "$NEG_TMP"

    if [ "$exit_code" -ne 0 ] && [ "$exit_code" -ne 3 ] && [ "$SEC_ATTEMPTED" = "true" ] && [ "$SEC_PURGED" != "true" ]; then
        printf "\n--- Diagnostics for disposable project '%s' ---\n" "$SEC_PROJECT" >&2
        kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" ps -a \
            --filter "label=com.docker.compose.project=${SEC_PROJECT}" \
            --format '  {{.Names}} state={{.State}} status={{.Status}}' 2>&1 | kiq_sec_redact_stream >&2 || true
    fi

    if [ "$SEC_ATTEMPTED" = "true" ] && [ "$SEC_PURGED" != "true" ]; then
        if [ "$SEC_MANIFEST_CREATED" != "true" ] || [ -z "$SEC_RUN_MANIFEST" ] || [ ! -f "$SEC_RUN_MANIFEST" ]; then
            kiq_log_err "CLEANUP FAILURE: refusing to purge '${SEC_PROJECT}' without verified current-run-owned manifest"
            CLEANUP_FAILED=true
        else
            local p_out="" p_rc=0
            p_out="$(ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME="$SEC_PROJECT" SUBNET="172.30.30.0/24" \
                EXTERNAL_KAFKA_1_PORT=29292 EXTERNAL_KAFKA_2_PORT=29293 EXTERNAL_KAFKA_3_PORT=29294 \
                "${REPO_ROOT}/scripts/stop-cluster.sh" purge \
                --confirm-project "$SEC_PROJECT" \
                --run-manifest "$SEC_RUN_MANIFEST" \
                --run-id "$RUN_ID" 2>&1)" || p_rc=$?
            if [ "$p_rc" -ne 0 ]; then
                kiq_log_err "CLEANUP FAILURE for disposable project '${SEC_PROJECT}' (exit=${p_rc}; manifest '${SEC_RUN_MANIFEST}' preserved):"
                printf "%s\n" "$p_out" | kiq_sec_redact_stream >&2
                CLEANUP_FAILED=true
            else
                SEC_PURGED=true
                if ! kiq_remove_owned_run_manifest "$SEC_RUN_MANIFEST" "$RUN_ID" "$SEC_PROJECT" "kraft"; then
                    kiq_log_err "CLEANUP FAILURE: purge succeeded for '${SEC_PROJECT}', but owned manifest removal failed (${SEC_RUN_MANIFEST})"
                    CLEANUP_FAILED=true
                else
                    SEC_MANIFEST_CREATED=false
                fi
            fi
        fi
    elif [ "$SEC_MANIFEST_CREATED" = "true" ] && [ "$CLEANUP_FAILED" != "true" ]; then
        if ! kiq_remove_owned_run_manifest "$SEC_RUN_MANIFEST" "$RUN_ID" "$SEC_PROJECT" "kraft"; then
            CLEANUP_FAILED=true
        else
            SEC_MANIFEST_CREATED=false
        fi
    fi

    local tid
    for tid in $REQUIRED_TEST_IDS; do
        if ! has_status "$tid"; then
            if [ -n "$SIGNAL_CAUGHT" ]; then
                set_status "$tid" "NOT_RUN" "Not executed due to signal ${SIGNAL_CAUGHT}"
            else
                set_status "$tid" "NOT_RUN" "Not executed before runner termination (rc=${exit_code})"
            fi
        fi
    done

    local pass_c fail_c blk_c nr_c skip_c
    pass_c="$(awk -F'\t' '$2=="PASS"{c++} END{print c+0}' "$LEDGER_FILE")"
    fail_c="$(awk -F'\t' '$2=="FAIL"{c++} END{print c+0}' "$LEDGER_FILE")"
    blk_c="$(awk -F'\t' '$2=="BLOCKED"{c++} END{print c+0}' "$LEDGER_FILE")"
    nr_c="$(awk -F'\t' '$2=="NOT_RUN"{c++} END{print c+0}' "$LEDGER_FILE")"
    skip_c="$(awk -F'\t' '$2=="SKIPPED"{c++} END{print c+0}' "$LEDGER_FILE")"
    rm -f "$LEDGER_FILE" "${LEDGER_FILE}.tmp"

    printf "\n=== KIQ-PR03 Live Security Qualification Summary (T4: ES01-ES18) ===\n"
    printf "PASS=%d FAIL=%d BLOCKED=%d NOT_RUN=%d SKIPPED=%d CLEANUP_FAILED=%s\n" \
        "$pass_c" "$fail_c" "$blk_c" "$nr_c" "$skip_c" "$CLEANUP_FAILED"

    if [ "$CLEANUP_FAILED" = "true" ]; then
        printf "Verdict: FAIL (CLEANUP FAILURE — residual resources/manifests preserved for inspection)\n"
        exit 1
    elif [ -n "$SIGNAL_CAUGHT" ]; then
        printf "Verdict: FAIL (interrupted by %s)\n" "$SIGNAL_CAUGHT"
        exit "$exit_code"
    elif [ "$exit_code" -eq 2 ] && [ "$pass_c" -eq 0 ] && [ "$blk_c" -eq 0 ]; then
        printf "Verdict: PRECONDITION_REJECTED (exit=2)\n"
        exit 2
    elif [ "$fail_c" -gt 0 ]; then
        printf "Verdict: FAIL\n"
        exit 1
    elif [ "$blk_c" -gt 0 ] || [ "$nr_c" -gt 0 ] || [ "$skip_c" -gt 0 ]; then
        printf "Verdict: QUALIFICATION_PENDING (required live security tests remain BLOCKED/NOT_RUN)\n"
        exit 3
    else
        printf "Verdict: PASS\n"
        exit 0
    fi
}
trap finalize_run EXIT
trap 'SIGNAL_CAUGHT=INT; exit 130' INT
trap 'SIGNAL_CAUGHT=TERM; exit 143' TERM

printf "=== KIQ-PR03 Real Docker Security Qualification (TLS / SASL_SSL / SCRAM / ACL) ===\n"
printf "Project:         %s (ENVIRONMENT=resilience-lab, KAFKA_SECURITY_MODE=sasl_ssl)\n" "$SEC_PROJECT"
printf "Run ID:          %s\n" "$RUN_ID"
printf "Timestamp (UTC): %s\n" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"

if ! DAEMON_ID="$(kiq_get_docker_daemon_id 2>/dev/null)" || [ -z "$DAEMON_ID" ]; then
    for tid in $REQUIRED_TEST_IDS; do
        set_status "$tid" "BLOCKED" "Docker daemon unreachable or daemon identity unverifiable"
    done
    exit 3
fi

SEC_RUN_MANIFEST="${MANIFEST_DIR}/${SEC_PROJECT}.run-manifest.json"
if ! check_disposable_project_clean "$SEC_PROJECT" "$DAEMON_ID" "$SEC_RUN_MANIFEST"; then
    exit 2
fi

pre_rc=0
ENVIRONMENT=resilience-lab PROFILE=local-dev COMPOSE_PROJECT_NAME="$SEC_PROJECT" SUBNET="172.30.30.0/24" \
    EXTERNAL_KAFKA_1_PORT=29292 EXTERNAL_KAFKA_2_PORT=29293 EXTERNAL_KAFKA_3_PORT=29294 \
    "${REPO_ROOT}/scripts/preflight.sh" --core-only || pre_rc=$?
if [ "$pre_rc" -ne 0 ]; then
    for tid in $REQUIRED_TEST_IDS; do
        set_status "$tid" "BLOCKED" "Secure KRaft preflight gate blocked (exit=${pre_rc})"
    done
    exit 3
fi

# R05, R10, R11: Exclusively create & verify daemon+project-bound run manifest BEFORE any mutation
if ! write_disposable_run_manifest "$SEC_RUN_MANIFEST" "$SEC_PROJECT" "$DAEMON_ID"; then
    exit 2
fi
SEC_MANIFEST_CREATED=true
SEC_ATTEMPTED=true

if ! ENVIRONMENT=resilience-lab PROFILE=local-dev COMPOSE_PROJECT_NAME="$SEC_PROJECT" SUBNET="172.30.30.0/24" \
    EXTERNAL_KAFKA_1_PORT=29292 EXTERNAL_KAFKA_2_PORT=29293 EXTERNAL_KAFKA_3_PORT=29294 \
    "${REPO_ROOT}/scripts/start-cluster.sh" --core-only; then
    set_status "ES01" "FAIL" "Failed to start secure KRaft cluster"
    exit 1
fi

# ES01 & ES02: Strict health verifies authenticated mTLS quorum & all 3 brokers
h_json="$(kiq_run_with_timeout "$CLIENT_TIMEOUT" env ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME="$SEC_PROJECT" SUBNET="172.30.30.0/24" \
    EXTERNAL_KAFKA_1_PORT=29292 EXTERNAL_KAFKA_2_PORT=29293 EXTERNAL_KAFKA_3_PORT=29294 \
    "${REPO_ROOT}/scripts/health-check.sh" --json)"
cid="$(printf "%s" "$h_json" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("cluster_id") or "")')"
set_status "ES01" "PASS" "Authenticated mTLS 3-controller KRaft quorum healthy (cluster=${cid})"
set_status "ES02" "PASS" "All 3 dedicated brokers registered via SASL_SSL SCRAM-SHA-512"

sec_dir="$(kiq_sec_env_secrets_dir "$DAEMON_ID" "$SEC_PROJECT")"
ca_fp1="$(openssl x509 -in "${sec_dir}/ca/ca.crt" -noout -fingerprint -sha256)"
net_name="${SEC_PROJECT}_kafka-network"

# R07 + R08: Mount ONLY isolated per-principal client secret dir with bounded timeout & verified daemon context
run_principal_client() {
    local principal="$1"; shift
    kiq_docker_timeout "$CLIENT_TIMEOUT" run --rm -i --network "$net_name" \
        -v "${sec_dir}/clients/by-principal/${principal}:/kiq-client-secrets:ro" \
        "confluentinc/cp-kafka:8.2.5" "$@"
}

# ES03 & ES06: Positive client execution context baseline (valid CA + HTTPS hostname + SCRAM-SHA-512)
if run_principal_client "app-a-producer" kafka-broker-api-versions \
    --bootstrap-server kafka-1:19092 --command-config /kiq-client-secrets/client.properties >/dev/null 2>&1; then
    set_status "ES03" "PASS" "Valid environment CA and HTTPS hostname verification succeeded"
    set_status "ES06" "PASS" "Valid SCRAM-SHA-512 credentials authenticated cleanly"
else
    set_status "ES03" "FAIL" "Valid TLS/SCRAM positive baseline failed"
    set_status "ES06" "FAIL" "Valid SCRAM authentication failed"
    exit 1
fi

# ES04 (R08): Untrusted CA rejected with SPECIFIC certificate trust error (not generic CLI/Docker error)
NEG_TMP="$(mktemp -d "${TMPDIR:-/tmp}/kiq-es-neg.XXXXXX")"
chmod 700 "$NEG_TMP"
openssl req -x509 -newkey rsa:2048 -nodes -keyout "${NEG_TMP}/rogue.key" -out "${NEG_TMP}/rogue.crt" -days 1 -subj "/CN=rogue-ca" >/dev/null 2>&1
printf "changeit\nchangeit\n" | keytool -importcert -noprompt -alias rogue -file "${NEG_TMP}/rogue.crt" -keystore "${NEG_TMP}/rogue.p12" -storetype PKCS12 >/dev/null 2>&1
cp "${sec_dir}/clients/by-principal/app-a-producer/client.properties" "${NEG_TMP}/rogue.properties"
sed -i.bak 's|truststore.p12|rogue.p12|g; s|ssl.truststore.password=.*|ssl.truststore.password=changeit|g' "${NEG_TMP}/rogue.properties"
es04_rc=0; es04_out=""
es04_out="$(kiq_docker_timeout "$CLIENT_TIMEOUT" run --rm --network "$net_name" -v "${NEG_TMP}:/kiq-client-secrets:ro" confluentinc/cp-kafka:8.2.5 \
    kafka-broker-api-versions --bootstrap-server kafka-1:19092 --command-config /kiq-client-secrets/rogue.properties 2>&1)" || es04_rc=$?
if [ "$es04_rc" -ne 0 ] && printf "%s" "$es04_out" | grep -Eqi "PKIX path building failed|unable to find valid certification path|SSLHandshakeException" && \
   ! printf "%s" "$es04_out" | grep -Eqi "Unable to find image|command not found|No such file"; then
    set_status "ES04" "PASS" "Untrusted CA rejected with explicit PKIX/SSLHandshakeException trust failure"
else
    set_status "ES04" "FAIL" "Untrusted CA did not produce specific certificate trust rejection (rc=${es04_rc})"
fi

# ES05 (R08): Wrong hostname rejected specifically by HTTPS endpoint identification (not generic failure)
brk1_cid="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" ps -qf "label=com.docker.compose.project=${SEC_PROJECT}" -f "label=com.docker.compose.service=kafka-1")"
brk1_ip="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$brk1_cid")"
es05_rc=0; es05_out=""
es05_out="$(run_principal_client "app-a-producer" kafka-broker-api-versions \
    --bootstrap-server "${brk1_ip}:19092" --command-config /kiq-client-secrets/client.properties 2>&1)" || es05_rc=$?
if [ "$es05_rc" -ne 0 ] && printf "%s" "$es05_out" | grep -Eqi "No subject alternative|CertificateException|HTTPS hostname|Host name .* does not match"; then
    set_status "ES05" "PASS" "Wrong hostname (${brk1_ip}) rejected specifically by HTTPS hostname verification"
else
    set_status "ES05" "FAIL" "Hostname verification did not report specific SAN/hostname mismatch (rc=${es05_rc})"
fi

# ES07: Wrong SCRAM password rejected with SaslAuthenticationException
cp "${sec_dir}/clients/by-principal/app-a-producer/client.properties" "${NEG_TMP}/badpw.properties"
cp "${sec_dir}/clients/by-principal/app-a-producer/truststore.p12" "${NEG_TMP}/truststore.p12"
sed -i.bak 's|password="[^"]*"|password="WRONG_SYNTHETIC_PASSWORD"|g' "${NEG_TMP}/badpw.properties"
es07_rc=0; es07_out=""
es07_out="$(kiq_docker_timeout "$CLIENT_TIMEOUT" run --rm --network "$net_name" -v "${NEG_TMP}:/kiq-client-secrets:ro" confluentinc/cp-kafka:8.2.5 \
    kafka-broker-api-versions --bootstrap-server kafka-1:19092 --command-config /kiq-client-secrets/badpw.properties 2>&1)" || es07_rc=$?
if [ "$es07_rc" -ne 0 ] && printf "%s" "$es07_out" | grep -Eqi "SaslAuthenticationException|Authentication failed"; then
    set_status "ES07" "PASS" "Wrong SCRAM password rejected with SaslAuthenticationException"
else
    set_status "ES07" "FAIL" "Wrong SCRAM password did not fail with SaslAuthenticationException (rc=${es07_rc})"
fi

# ES08 (R08): Unauthenticated PLAINTEXT client rejected by Kafka SASL_SSL listener (distinguished from Docker/CLI errors)
es08_rc=0; es08_out=""
es08_out="$(kiq_docker_timeout "$CLIENT_TIMEOUT" run --rm --network "$net_name" confluentinc/cp-kafka:8.2.5 \
    kafka-broker-api-versions --bootstrap-server kafka-1:19092 2>&1)" || es08_rc=$?
if [ "$es08_rc" -ne 0 ] && \
   printf "%s" "$es08_out" | grep -Eqi "Disconnect|EOF|Timed out|TimeoutException|Broker may not be available|Connection.*closed|SSL" && \
   ! printf "%s" "$es08_out" | grep -Eqi "Unable to find image|command not found|No such container|permission denied"; then
    set_status "ES08" "PASS" "Unauthenticated PLAINTEXT client rejected cleanly at Kafka SASL_SSL protocol boundary"
else
    set_status "ES08" "FAIL" "Unauthenticated PLAINTEXT rejection lacked Kafka protocol failure evidence (rc=${es08_rc})"
fi
rm -rf "$NEG_TMP"
NEG_TMP=""

# Seed app-a.events and app-b.events via admin principal for ES09-ES15 ACL checks
kiq_run_with_timeout "$CLIENT_TIMEOUT" env ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME="$SEC_PROJECT" SUBNET="172.30.30.0/24" \
    EXTERNAL_KAFKA_1_PORT=29292 EXTERNAL_KAFKA_2_PORT=29293 EXTERNAL_KAFKA_3_PORT=29294 \
    "${REPO_ROOT}/scripts/compose.sh" exec -T kafka-1 \
    kafka-topics --bootstrap-server kafka-1:19092 --command-config /etc/kafka/secrets/broker-admin.properties \
    --create --topic "app-a.events" --partitions 3 --replication-factor 3 --config min.insync.replicas=2 >/dev/null
kiq_run_with_timeout "$CLIENT_TIMEOUT" env ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME="$SEC_PROJECT" SUBNET="172.30.30.0/24" \
    EXTERNAL_KAFKA_1_PORT=29292 EXTERNAL_KAFKA_2_PORT=29293 EXTERNAL_KAFKA_3_PORT=29294 \
    "${REPO_ROOT}/scripts/compose.sh" exec -T kafka-1 \
    kafka-topics --bootstrap-server kafka-1:19092 --command-config /etc/kafka/secrets/broker-admin.properties \
    --create --topic "app-b.events" --partitions 3 --replication-factor 3 --config min.insync.replicas=2 >/dev/null

# ES09: Producer A writes app-a.events
if printf "msg-app-a\n" | run_principal_client "app-a-producer" kafka-console-producer \
    --bootstrap-server kafka-1:19092 --producer.config /kiq-client-secrets/client.properties \
    --topic "app-a.events" --producer-property acks=all >/dev/null 2>&1; then
    set_status "ES09" "PASS" "app-a-producer wrote to authorized app-a.events topic"
else
    set_status "ES09" "FAIL" "app-a-producer failed to write authorized topic"
fi

# ES10: Producer A denied writing app-b.events
es10_rc=0; es10_out=""
es10_out="$(printf "denied-msg\n" | run_principal_client "app-a-producer" kafka-console-producer \
    --bootstrap-server kafka-1:19092 --producer.config /kiq-client-secrets/client.properties \
    --topic "app-b.events" --producer-property acks=all 2>&1)" || es10_rc=$?
if [ "$es10_rc" -ne 0 ] && printf "%s" "$es10_out" | grep -Eqi "TopicAuthorizationException|Not authorized"; then
    set_status "ES10" "PASS" "app-a-producer denied write to app-b.events (TopicAuthorizationException)"
else
    set_status "ES10" "FAIL" "Cross-application write was not rejected with authorization error (rc=${es10_rc})"
fi

# ES11: Consumer A reads app-a.events in app-a.cg1
got_a="$(run_principal_client "app-a-consumer" kafka-console-consumer \
    --bootstrap-server kafka-1:19092 --consumer.config /kiq-client-secrets/client.properties \
    --topic "app-a.events" --group "app-a.cg1" --from-beginning --max-messages 1 --timeout-ms 15000 2>/dev/null | head -n 1 | tr -d '\r')"
if [ "$got_a" = "msg-app-a" ]; then
    set_status "ES11" "PASS" "app-a-consumer read authorized app-a.events with group app-a.cg1"
else
    set_status "ES11" "FAIL" "app-a-consumer failed authorized read"
fi

# ES12 & ES13: Consumer A denied app-b.events and denied app-b.cg1
es12_rc=0; es12_out=""
es12_out="$(run_principal_client "app-a-consumer" kafka-console-consumer \
    --bootstrap-server kafka-1:19092 --consumer.config /kiq-client-secrets/client.properties \
    --topic "app-b.events" --group "app-a.cg2" --from-beginning --max-messages 1 --timeout-ms 8000 2>&1)" || es12_rc=$?
if [ "$es12_rc" -ne 0 ] && printf "%s" "$es12_out" | grep -Eqi "TopicAuthorizationException|Not authorized"; then
    set_status "ES12" "PASS" "app-a-consumer denied reading app-b.events"
else
    set_status "ES12" "FAIL" "Cross-application read was not denied (rc=${es12_rc})"
fi
es13_rc=0; es13_out=""
es13_out="$(run_principal_client "app-a-consumer" kafka-console-consumer \
    --bootstrap-server kafka-1:19092 --consumer.config /kiq-client-secrets/client.properties \
    --topic "app-a.events" --group "app-b.cg1" --from-beginning --max-messages 1 --timeout-ms 8000 2>&1)" || es13_rc=$?
if [ "$es13_rc" -ne 0 ] && printf "%s" "$es13_out" | grep -Eqi "GroupAuthorizationException|Not authorized"; then
    set_status "ES13" "PASS" "app-a-consumer denied unauthorized group app-b.cg1"
else
    set_status "ES13" "FAIL" "Cross-application consumer group was not denied (rc=${es13_rc})"
fi

# ES14 (R08): Application principal denied BOTH topic deletion AND topic configuration alteration
es14_del_rc=0; es14_del_out=""
es14_del_out="$(run_principal_client "app-a-producer" kafka-topics \
    --bootstrap-server kafka-1:19092 --command-config /kiq-client-secrets/client.properties \
    --delete --topic "app-a.events" 2>&1)" || es14_del_rc=$?
es14_alt_rc=0; es14_alt_out=""
es14_alt_out="$(run_principal_client "app-a-producer" kafka-configs \
    --bootstrap-server kafka-1:19092 --command-config /kiq-client-secrets/client.properties \
    --alter --entity-type topics --entity-name "app-a.events" --add-config retention.ms=60000 2>&1)" || es14_alt_rc=$?
if [ "$es14_del_rc" -ne 0 ] && printf "%s" "$es14_del_out" | grep -Eqi "TopicAuthorizationException|Not authorized" && \
   [ "$es14_alt_rc" -ne 0 ] && printf "%s" "$es14_alt_out" | grep -Eqi "TopicAuthorizationException|ClusterAuthorizationException|Not authorized"; then
    set_status "ES14" "PASS" "Application principal denied BOTH unauthorized topic deletion AND topic config alteration"
else
    set_status "ES14" "FAIL" "Application admin denial incomplete (del_rc=${es14_del_rc}, alt_rc=${es14_alt_rc})"
fi

# ES15 (R08): REAL transactional isolation (authorized app-a. tx committed/aborted visibility + unauthorized app-b. tx denied)
tx_topic="app-a.tx-events"
kiq_run_with_timeout "$CLIENT_TIMEOUT" env ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME="$SEC_PROJECT" SUBNET="172.30.30.0/24" \
    EXTERNAL_KAFKA_1_PORT=29292 EXTERNAL_KAFKA_2_PORT=29293 EXTERNAL_KAFKA_3_PORT=29294 \
    "${REPO_ROOT}/scripts/compose.sh" exec -T kafka-1 \
    kafka-topics --bootstrap-server kafka-1:19092 --command-config /etc/kafka/secrets/broker-admin.properties \
    --create --topic "$tx_topic" --partitions 1 --replication-factor 3 --config min.insync.replicas=2 >/dev/null

es15_pos_rc=0; es15_pos_out=""
es15_pos_out="$(kiq_docker_timeout 90 run --rm --network "$net_name" \
    -v "${REPO_ROOT}/tests/fixtures:/fixtures:ro" \
    -v "${sec_dir}/clients/by-principal/app-a-producer:/kiq-prod-secrets:ro" \
    -v "${sec_dir}/clients/by-principal/app-a-consumer:/kiq-cons-secrets:ro" \
    "confluentinc/cp-kafka:8.2.5" sh -c '
        sed "s|/kiq-client-secrets/|/kiq-prod-secrets/|g" /kiq-prod-secrets/client.properties > /tmp/prod.properties &&
        sed "s|/kiq-client-secrets/|/kiq-cons-secrets/|g" /kiq-cons-secrets/client.properties > /tmp/cons.properties &&
        java -cp "/usr/share/java/kafka/*" /fixtures/KraftTxProbe.java \
            kafka-1:19092 "'"${tx_topic}"'" "app-a.tx-'"${RUN_ID}"'" \
            "tx-commit-'"${RUN_ID}"'" "tx-abort-'"${RUN_ID}"'" "tx-sentinel-'"${RUN_ID}"'" \
            /tmp/prod.properties /tmp/cons.properties "app-a.tx-cg-"
    ' 2>&1)" || es15_pos_rc=$?

es15_neg_rc=0; es15_neg_out=""
es15_neg_out="$(kiq_docker_timeout 60 run --rm --network "$net_name" \
    -v "${REPO_ROOT}/tests/fixtures:/fixtures:ro" \
    -v "${sec_dir}/clients/by-principal/app-a-producer:/kiq-client-secrets:ro" \
    "confluentinc/cp-kafka:8.2.5" \
    java -cp "/usr/share/java/kafka/*" /fixtures/KraftTxProbe.java \
        --expect-tx-auth-denied kafka-1:19092 "app-b.tx-denied-${RUN_ID}" /kiq-client-secrets/client.properties 2>&1)" || es15_neg_rc=$?

if [ "$es15_pos_rc" -eq 0 ] && printf "%s" "$es15_pos_out" | grep -q '"aborted_visible_read_committed": false' && \
   [ "$es15_neg_rc" -eq 0 ] && printf "%s" "$es15_neg_out" | grep -q '"tx_auth_denied": true'; then
    set_status "ES15" "PASS" "Real transactional isolation (commit/abort visibility) passed on app-a. and unauthorized app-b. tx denied"
else
    set_status "ES15" "FAIL" "Real transactional qualification failed (pos_rc=${es15_pos_rc}, neg_rc=${es15_neg_rc})"
fi

# ES16: Secure health, readiness, topic management, AND exact ACL verification succeed
if ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME="$SEC_PROJECT" SUBNET="172.30.30.0/24" \
       EXTERNAL_KAFKA_1_PORT=29292 EXTERNAL_KAFKA_2_PORT=29293 EXTERNAL_KAFKA_3_PORT=29294 \
       "${REPO_ROOT}/scripts/health-check.sh" --json >/dev/null && \
   ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME="$SEC_PROJECT" SUBNET="172.30.30.0/24" \
       EXTERNAL_KAFKA_1_PORT=29292 EXTERNAL_KAFKA_2_PORT=29293 EXTERNAL_KAFKA_3_PORT=29294 \
       "${REPO_ROOT}/scripts/readiness-probe.sh" --mode internal --expected-cluster-id "$cid" >/dev/null && \
   ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME="$SEC_PROJECT" SUBNET="172.30.30.0/24" \
       EXTERNAL_KAFKA_1_PORT=29292 EXTERNAL_KAFKA_2_PORT=29293 EXTERNAL_KAFKA_3_PORT=29294 \
       "${REPO_ROOT}/scripts/create-topics.sh" >/dev/null && \
   ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME="$SEC_PROJECT" SUBNET="172.30.30.0/24" \
       EXTERNAL_KAFKA_1_PORT=29292 EXTERNAL_KAFKA_2_PORT=29293 EXTERNAL_KAFKA_3_PORT=29294 \
       "${REPO_ROOT}/scripts/acl-bootstrap.sh" --verify >/dev/null; then
    set_status "ES16" "PASS" "Secure health, scoped readiness probe, topic management, and exact ACL verify succeeded"
else
    set_status "ES16" "FAIL" "Secure management or ACL verify commands failed"
fi

# ES17 (R08): Restart preserves Cluster ID & CA fingerprint AND durable SCRAM revocation persists across restart
ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME="$SEC_PROJECT" SUBNET="172.30.30.0/24" \
    EXTERNAL_KAFKA_1_PORT=29292 EXTERNAL_KAFKA_2_PORT=29293 EXTERNAL_KAFKA_3_PORT=29294 \
    "${REPO_ROOT}/scripts/acl-bootstrap.sh" --revoke-user app-b-producer
ENVIRONMENT=resilience-lab PROFILE=local-dev COMPOSE_PROJECT_NAME="$SEC_PROJECT" SUBNET="172.30.30.0/24" \
    EXTERNAL_KAFKA_1_PORT=29292 EXTERNAL_KAFKA_2_PORT=29293 EXTERNAL_KAFKA_3_PORT=29294 \
    "${REPO_ROOT}/scripts/stop-cluster.sh" restart --core-only
cid2="$(kiq_run_with_timeout "$CLIENT_TIMEOUT" env ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME="$SEC_PROJECT" SUBNET="172.30.30.0/24" \
    EXTERNAL_KAFKA_1_PORT=29292 EXTERNAL_KAFKA_2_PORT=29293 EXTERNAL_KAFKA_3_PORT=29294 \
    "${REPO_ROOT}/scripts/health-check.sh" --json | python3 -c 'import json,sys; print(json.load(sys.stdin).get("cluster_id") or "")')"
ca_fp2="$(openssl x509 -in "${sec_dir}/ca/ca.crt" -noout -fingerprint -sha256)"
rev_rc=0; rev_out=""
rev_out="$(run_principal_client "app-b-producer" kafka-broker-api-versions \
    --bootstrap-server kafka-1:19092 --command-config /kiq-client-secrets/client.properties 2>&1)" || rev_rc=$?
if [ "$cid2" = "$cid" ] && [ "$ca_fp2" = "$ca_fp1" ] && \
   [ "$rev_rc" -ne 0 ] && printf "%s" "$rev_out" | grep -Eqi "SaslAuthenticationException|Authentication failed"; then
    # Explicitly re-enroll app-b-producer and verify authentication restores cleanly
    ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME="$SEC_PROJECT" SUBNET="172.30.30.0/24" \
        EXTERNAL_KAFKA_1_PORT=29292 EXTERNAL_KAFKA_2_PORT=29293 EXTERNAL_KAFKA_3_PORT=29294 \
        "${REPO_ROOT}/scripts/acl-bootstrap.sh" --reenroll-user app-b-producer --confirm-reenroll app-b-producer
    if run_principal_client "app-b-producer" kafka-broker-api-versions \
        --bootstrap-server kafka-1:19092 --command-config /kiq-client-secrets/client.properties >/dev/null 2>&1; then
        set_status "ES17" "PASS" "Restart preserved Cluster ID & CA fingerprint; durable revocation persisted across restart until explicit re-enrollment"
    else
        set_status "ES17" "FAIL" "Explicit re-enrollment of revoked principal failed authentication check"
    fi
else
    set_status "ES17" "FAIL" "Restart preservation or durable SCRAM revocation failed (cid2=${cid2}, rev_rc=${rev_rc})"
fi

# ES18 (R08): Live lab admission (executes REAL live Cluster ID query — NO bypass!)
es18_allow_out="" es18_allow_rc=0
es18_allow_out="$(ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME="$SEC_PROJECT" SUBNET="172.30.30.0/24" \
    EXTERNAL_KAFKA_1_PORT=29292 EXTERNAL_KAFKA_2_PORT=29293 EXTERNAL_KAFKA_3_PORT=29294 \
    "${REPO_ROOT}/scripts/environment-admission.sh" --operation broker_stop \
    --expected-cluster-id "$cid" --authorize-lab "${SEC_PROJECT}:${cid}" --json 2>&1)" || es18_allow_rc=$?
es18_deny_rc=0
ENVIRONMENT=integration COMPOSE_PROJECT_NAME="$SEC_PROJECT" SUBNET="172.30.30.0/24" \
    EXTERNAL_KAFKA_1_PORT=29292 EXTERNAL_KAFKA_2_PORT=29293 EXTERNAL_KAFKA_3_PORT=29294 \
    "${REPO_ROOT}/scripts/environment-admission.sh" --operation broker_stop \
    --expected-cluster-id "$cid" --authorize-lab "${SEC_PROJECT}:${cid}" --json >/dev/null 2>&1 || es18_deny_rc=$?
if [ "$es18_allow_rc" -eq 0 ] && printf "%s" "$es18_allow_out" | grep -q '"decision": "ALLOW"' && \
   printf "%s" "$es18_allow_out" | grep -q "\"live_cluster_id\": \"${cid}\"" && [ "$es18_deny_rc" -ne 0 ]; then
    set_status "ES18" "PASS" "Live lab admission independently verified live Cluster ID (${cid}), allowed lab, and denied integration"
else
    set_status "ES18" "FAIL" "Live lab admission verification failed (allow_rc=${es18_allow_rc}, deny_rc=${es18_deny_rc})"
fi
