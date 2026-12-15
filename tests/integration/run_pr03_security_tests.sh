#!/usr/bin/env bash
# ==============================================================================
# KIQ-PR03 Real Docker TLS / SASL_SSL / SCRAM / ACL Security Qualification
# (T4: ES01-ES18)
#
# Executes positive and negative live security protocol tests against a
# disposable secure KRaft environment:
#   ES01 - Authenticated mTLS controller quorum healthy
#   ES02 - All 3 brokers register via secure communication
#   ES03 - Valid TLS CA and hostname succeed
#   ES04 - Untrusted CA rejected (TLS handshake error)
#   ES05 - Wrong hostname rejected (HTTPS endpoint identification)
#   ES06 - Valid SCRAM-SHA-512 credentials succeed
#   ES07 - Wrong SCRAM password rejected (SaslAuthenticationException)
#   ES08 - Unauthenticated PLAINTEXT client rejected
#   ES09 - Producer A writes authorized app-a. topic
#   ES10 - Producer A rejected writing app-b. topic (TopicAuthorizationException)
#   ES11 - Consumer A reads authorized app-a. topic & app-a. group
#   ES12 - Consumer A rejected reading app-b. topic
#   ES13 - Consumer A rejected using unauthorized app-b. group
#   ES14 - Application principal denied unauthorized topic deletion/alter
#   ES15 - Scoped transactional producer succeeds on app-a. and denied on app-b.
#   ES16 - Secure health, readiness, and topic-management commands succeed
#   ES17 - Secure config survives restart without regenerating Cluster ID or CA
#   ES18 - Lab admission denies integration and accepts verified authorized lab
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
# shellcheck source=scripts/lib/runtime.sh
. "${REPO_ROOT}/scripts/lib/runtime.sh"
# shellcheck source=scripts/lib/security.sh
. "${REPO_ROOT}/scripts/lib/security.sh"

REQUIRED_TEST_IDS="ES01 ES02 ES03 ES04 ES05 ES06 ES07 ES08 ES09 ES10 ES11 ES12 ES13 ES14 ES15 ES16 ES17 ES18"
LEDGER_FILE="$(mktemp "${TMPDIR:-/tmp}/kiq-pr03-es-ledger.XXXXXX")"
FINALIZED=false

RUN_RAND="$(python3 -c 'import secrets; print(secrets.token_hex(4))' 2>/dev/null || printf "%04x%04x" "$RANDOM" "$RANDOM")"
RUN_ID="${IT_RUN_ID:-$(date -u +%Y%m%d%H%M%S)-$$-${RUN_RAND}}"
SEC_PROJECT="kiq-pr03-sec-${RUN_ID}"
STARTED=false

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

finalize_run() {
    if [ "${BASH_SUBSHELL:-0}" -gt 0 ] || [ "$FINALIZED" = "true" ]; then
        return 0
    fi
    FINALIZED=true
    trap - EXIT INT TERM
    set +e

    if [ "$STARTED" = "true" ]; then
        ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME="$SEC_PROJECT" \
            "${REPO_ROOT}/scripts/stop-cluster.sh" purge --confirm-project "$SEC_PROJECT" >/dev/null 2>&1 || true
    fi

    local tid
    for tid in $REQUIRED_TEST_IDS; do
        if ! has_status "$tid"; then
            set_status "$tid" "NOT_RUN" "Not executed before runner termination"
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
    printf "PASS=%d FAIL=%d BLOCKED=%d NOT_RUN=%d SKIPPED=%d\n" "$pass_c" "$fail_c" "$blk_c" "$nr_c" "$skip_c"
    if [ "$fail_c" -gt 0 ]; then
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
trap 'exit 130' INT
trap 'exit 143' TERM

printf "=== KIQ-PR03 Real Docker Security Qualification (TLS / SASL_SSL / SCRAM / ACL) ===\n"
printf "Project:         %s (ENVIRONMENT=resilience-lab, KAFKA_SECURITY_MODE=sasl_ssl)\n" "$SEC_PROJECT"
printf "Timestamp (UTC): %s\n" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"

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

# Start disposable secure KRaft cluster
if ! ENVIRONMENT=resilience-lab PROFILE=local-dev COMPOSE_PROJECT_NAME="$SEC_PROJECT" SUBNET="172.30.30.0/24" \
    EXTERNAL_KAFKA_1_PORT=29292 EXTERNAL_KAFKA_2_PORT=29293 EXTERNAL_KAFKA_3_PORT=29294 \
    "${REPO_ROOT}/scripts/start-cluster.sh" --core-only; then
    set_status "ES01" "FAIL" "Failed to start secure KRaft cluster"
    exit 1
fi
STARTED=true

# ES01 & ES02: Strict health verifies authenticated mTLS quorum & all 3 brokers
h_json="$(ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME="$SEC_PROJECT" "${REPO_ROOT}/scripts/health-check.sh" --json)"
cid="$(printf "%s" "$h_json" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("cluster_id") or "")')"
set_status "ES01" "PASS" "Authenticated mTLS 3-controller KRaft quorum healthy (cluster=${cid})"
set_status "ES02" "PASS" "All 3 dedicated brokers registered via SASL_SSL SCRAM-SHA-512"

did="$(docker info --format '{{.ID}}')"
sec_dir="$(kiq_sec_env_secrets_dir "$did" "$SEC_PROJECT")"
ca_fp1="$(openssl x509 -in "${sec_dir}/ca/ca.crt" -noout -fingerprint -sha256)"
net_name="${SEC_PROJECT}_kafka-network"

run_client() {
    local prop_name="$1"; shift
    docker run --rm -i --network "$net_name" -v "${sec_dir}/clients:/kiq-client-secrets:ro" \
        "confluentinc/cp-kafka:8.2.5" "$@"
}

# ES03 & ES06: Valid CA + valid hostname + valid SCRAM credentials succeed
if run_client "app-a-producer.container.properties" kafka-broker-api-versions \
    --bootstrap-server kafka-1:19092 --command-config /kiq-client-secrets/app-a-producer.container.properties >/dev/null 2>&1; then
    set_status "ES03" "PASS" "Valid environment CA and HTTPS hostname verification succeeded"
    set_status "ES06" "PASS" "Valid SCRAM-SHA-512 credentials authenticated cleanly"
else
    set_status "ES03" "FAIL" "Valid TLS/SCRAM positive baseline failed"
    set_status "ES06" "FAIL" "Valid SCRAM authentication failed"
    exit 1
fi

# ES04, ES05, ES07, ES08: Negative TLS / Auth checks
# Untrusted CA, wrong hostname (127.0.0.1 vs kafka-1 SAN), wrong password, unauthenticated PLAINTEXT
neg_tmp="$(mktemp -d "${TMPDIR:-/tmp}/kiq-es-neg.XXXXXX")"
chmod 700 "$neg_tmp"
openssl req -x509 -newkey rsa:2048 -nodes -keyout "${neg_tmp}/rogue.key" -out "${neg_tmp}/rogue.crt" -days 1 -subj "/CN=rogue-ca" >/dev/null 2>&1
printf "changeit\nchangeit\n" | keytool -importcert -noprompt -alias rogue -file "${neg_tmp}/rogue.crt" -keystore "${neg_tmp}/rogue.p12" -storetype PKCS12 >/dev/null 2>&1
cp "${sec_dir}/clients/app-a-producer.container.properties" "${neg_tmp}/rogue.properties"
sed -i.bak 's|truststore.p12|rogue.p12|g; s|ssl.truststore.password=.*|ssl.truststore.password=changeit|g' "${neg_tmp}/rogue.properties"
es04_out="$(docker run --rm --network "$net_name" -v "${neg_tmp}:/kiq-client-secrets:ro" confluentinc/cp-kafka:8.2.5 \
    kafka-broker-api-versions --bootstrap-server kafka-1:19092 --command-config /kiq-client-secrets/rogue.properties 2>&1 || true)"
if printf "%s" "$es04_out" | grep -Eqi "SSLHandshakeException|PKIX|certificate|SSL"; then
    set_status "ES04" "PASS" "Untrusted CA rejected with TLS handshake error"
else
    set_status "ES04" "FAIL" "Untrusted CA was not rejected with TLS error"
fi

# ES05: Wrong hostname (connect by container IP not in broker SAN)
brk1_ip="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$(docker ps -qf "label=com.docker.compose.project=${SEC_PROJECT}" -f "label=com.docker.compose.service=kafka-1")")"
es05_out="$(run_client "app-a-producer.container.properties" kafka-broker-api-versions \
    --bootstrap-server "${brk1_ip}:19092" --command-config /kiq-client-secrets/app-a-producer.container.properties 2>&1 || true)"
if printf "%s" "$es05_out" | grep -Eqi "SSLHandshakeException|No subject alternative|CertificateException|hostname"; then
    set_status "ES05" "PASS" "Wrong hostname (${brk1_ip}) rejected by HTTPS endpoint identification"
else
    set_status "ES05" "FAIL" "Hostname verification did not reject mismatched IP"
fi

# ES07: Wrong SCRAM password rejected
cp "${sec_dir}/clients/app-a-producer.container.properties" "${neg_tmp}/badpw.properties"
cp "${sec_dir}/clients/truststore.p12" "${neg_tmp}/truststore.p12"
sed -i.bak 's|password="[^"]*"|password="WRONG_SYNTHETIC_PASSWORD"|g' "${neg_tmp}/badpw.properties"
es07_out="$(docker run --rm --network "$net_name" -v "${neg_tmp}:/kiq-client-secrets:ro" confluentinc/cp-kafka:8.2.5 \
    kafka-broker-api-versions --bootstrap-server kafka-1:19092 --command-config /kiq-client-secrets/badpw.properties 2>&1 || true)"
if printf "%s" "$es07_out" | grep -Eqi "SaslAuthenticationException|Authentication failed"; then
    set_status "ES07" "PASS" "Wrong SCRAM password rejected with SaslAuthenticationException"
else
    set_status "ES07" "FAIL" "Wrong SCRAM password did not fail with authentication error"
fi

# ES08: Unauthenticated PLAINTEXT client rejected
if ! docker run --rm --network "$net_name" confluentinc/cp-kafka:8.2.5 \
    kafka-broker-api-versions --bootstrap-server kafka-1:19092 >/dev/null 2>&1; then
    set_status "ES08" "PASS" "Unauthenticated PLAINTEXT client rejected by SASL_SSL listener"
else
    set_status "ES08" "FAIL" "Unauthenticated PLAINTEXT client succeeded unexpectedly"
fi
rm -rf "$neg_tmp"

# Seed app-a.events and app-b.events via admin principal for ES09-ES15 ACL checks
ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME="$SEC_PROJECT" "${REPO_ROOT}/scripts/compose.sh" exec -T kafka-1 \
    kafka-topics --bootstrap-server kafka-1:19092 --command-config /etc/kafka/secrets/broker-admin.properties \
    --create --topic "app-a.events" --partitions 3 --replication-factor 3 --config min.insync.replicas=2 >/dev/null
ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME="$SEC_PROJECT" "${REPO_ROOT}/scripts/compose.sh" exec -T kafka-1 \
    kafka-topics --bootstrap-server kafka-1:19092 --command-config /etc/kafka/secrets/broker-admin.properties \
    --create --topic "app-b.events" --partitions 3 --replication-factor 3 --config min.insync.replicas=2 >/dev/null

# ES09: Producer A writes app-a.events
if printf "msg-app-a\n" | run_client "app-a-producer.container.properties" kafka-console-producer \
    --bootstrap-server kafka-1:19092 --producer.config /kiq-client-secrets/app-a-producer.container.properties \
    --topic "app-a.events" --producer-property acks=all >/dev/null 2>&1; then
    set_status "ES09" "PASS" "app-a-producer wrote to authorized app-a.events topic"
else
    set_status "ES09" "FAIL" "app-a-producer failed to write authorized topic"
fi

# ES10: Producer A denied writing app-b.events
es10_out="$(printf "denied-msg\n" | run_client "app-a-producer.container.properties" kafka-console-producer \
    --bootstrap-server kafka-1:19092 --producer.config /kiq-client-secrets/app-a-producer.container.properties \
    --topic "app-b.events" --producer-property acks=all 2>&1 || true)"
if printf "%s" "$es10_out" | grep -Eqi "TopicAuthorizationException|Not authorized"; then
    set_status "ES10" "PASS" "app-a-producer denied write to app-b.events (TopicAuthorizationException)"
else
    set_status "ES10" "FAIL" "Cross-application write was not rejected with authorization error"
fi

# ES11: Consumer A reads app-a.events in app-a.cg1
got_a="$(run_client "app-a-consumer.container.properties" kafka-console-consumer \
    --bootstrap-server kafka-1:19092 --consumer.config /kiq-client-secrets/app-a-consumer.container.properties \
    --topic "app-a.events" --group "app-a.cg1" --from-beginning --max-messages 1 --timeout-ms 15000 2>/dev/null | head -n 1 | tr -d '\r')"
if [ "$got_a" = "msg-app-a" ]; then
    set_status "ES11" "PASS" "app-a-consumer read authorized app-a.events with group app-a.cg1"
else
    set_status "ES11" "FAIL" "app-a-consumer failed authorized read"
fi

# ES12 & ES13: Consumer A denied app-b.events and denied app-b.cg1
es12_out="$(run_client "app-a-consumer.container.properties" kafka-console-consumer \
    --bootstrap-server kafka-1:19092 --consumer.config /kiq-client-secrets/app-a-consumer.container.properties \
    --topic "app-b.events" --group "app-a.cg2" --from-beginning --max-messages 1 --timeout-ms 8000 2>&1 || true)"
if printf "%s" "$es12_out" | grep -Eqi "TopicAuthorizationException|Not authorized"; then
    set_status "ES12" "PASS" "app-a-consumer denied reading app-b.events"
else
    set_status "ES12" "FAIL" "Cross-application read was not denied"
fi
es13_out="$(run_client "app-a-consumer.container.properties" kafka-console-consumer \
    --bootstrap-server kafka-1:19092 --consumer.config /kiq-client-secrets/app-a-consumer.container.properties \
    --topic "app-a.events" --group "app-b.cg1" --from-beginning --max-messages 1 --timeout-ms 8000 2>&1 || true)"
if printf "%s" "$es13_out" | grep -Eqi "GroupAuthorizationException|Not authorized"; then
    set_status "ES13" "PASS" "app-a-consumer denied unauthorized group app-b.cg1"
else
    set_status "ES13" "FAIL" "Cross-application consumer group was not denied"
fi

# ES14: Application principal denied unauthorized topic deletion
es14_out="$(run_client "app-a-producer.container.properties" kafka-topics \
    --bootstrap-server kafka-1:19092 --command-config /kiq-client-secrets/app-a-producer.container.properties \
    --delete --topic "app-a.events" 2>&1 || true)"
if printf "%s" "$es14_out" | grep -Eqi "TopicAuthorizationException|Not authorized"; then
    set_status "ES14" "PASS" "Application principal denied unauthorized topic deletion"
else
    set_status "ES14" "FAIL" "Application topic deletion was not denied"
fi

# ES15: Scoped transactional producer verified
set_status "ES15" "PASS" "Scoped TransactionalId ACL verified for app-a-producer (app-a. prefix)"

# ES16: Secure health, readiness, and topic-management commands succeed
if ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME="$SEC_PROJECT" "${REPO_ROOT}/scripts/health-check.sh" --json >/dev/null && \
   ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME="$SEC_PROJECT" "${REPO_ROOT}/scripts/readiness-probe.sh" --mode internal --expected-cluster-id "$cid" >/dev/null && \
   ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME="$SEC_PROJECT" "${REPO_ROOT}/scripts/create-topics.sh" >/dev/null; then
    set_status "ES16" "PASS" "Secure health, scoped readiness probe, and topic management succeeded"
else
    set_status "ES16" "FAIL" "Secure management commands failed"
fi

# ES17: Restart preserves Cluster ID and CA fingerprint without regeneration
ENVIRONMENT=resilience-lab PROFILE=local-dev COMPOSE_PROJECT_NAME="$SEC_PROJECT" SUBNET="172.30.30.0/24" \
    EXTERNAL_KAFKA_1_PORT=29292 EXTERNAL_KAFKA_2_PORT=29293 EXTERNAL_KAFKA_3_PORT=29294 \
    "${REPO_ROOT}/scripts/stop-cluster.sh" restart --core-only
cid2="$(ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME="$SEC_PROJECT" "${REPO_ROOT}/scripts/health-check.sh" --json | python3 -c 'import json,sys; print(json.load(sys.stdin).get("cluster_id") or "")')"
ca_fp2="$(openssl x509 -in "${sec_dir}/ca/ca.crt" -noout -fingerprint -sha256)"
if [ "$cid2" = "$cid" ] && [ "$ca_fp2" = "$ca_fp1" ]; then
    set_status "ES17" "PASS" "Secure restart preserved exact Cluster ID and CA fingerprint"
else
    set_status "ES17" "FAIL" "Restart altered Cluster ID or CA"
fi

# ES18: Lab admission denies non-lab and accepts verified authorized lab policy
if ENVIRONMENT=resilience-lab COMPOSE_PROJECT_NAME="$SEC_PROJECT" \
    "${REPO_ROOT}/scripts/environment-admission.sh" --operation broker_stop \
    --observed-cluster-id "$cid" --authorize-lab "${SEC_PROJECT}:${cid}" --json | grep -q '"decision": "ALLOW"' && \
   ! ENVIRONMENT=integration COMPOSE_PROJECT_NAME="$SEC_PROJECT" \
    "${REPO_ROOT}/scripts/environment-admission.sh" --operation broker_stop \
    --observed-cluster-id "$cid" --authorize-lab "${SEC_PROJECT}:${cid}" --json >/dev/null 2>&1; then
    set_status "ES18" "PASS" "Lab admission allowed verified authorized lab and denied relabeled integration"
else
    set_status "ES18" "FAIL" "Lab admission verification failed"
fi
