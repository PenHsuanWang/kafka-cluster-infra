#!/usr/bin/env bash
# ==============================================================================
# KIQ-PR03 TLS Certificate, Secret Management & Redaction Library
# (WP03.3, WP03.5, WP03.7)
#
# Responsibilities:
#   - Resolve daemon+project-scoped protected secrets directory outside Git.
#   - Reject path traversal, symlinks, missing secrets, and world-readable perms.
#   - Generate environment-scoped CA + per-node TLS certs & PKCS12 stores via
#     OpenSSL (never silently regenerates an established CA).
#   - Validate existing certificates (valid X.509, expiry >= min days, CA chain,
#     key-cert public-key match, DNS & IP SAN match, environment binding).
#   - Generate pre-salted SCRAM-SHA-512 verifiers (PBKDF2-HMAC-SHA512) and
#     protected per-node / per-client properties files (0600 perms).
#   - Validate declarative principal/namespace policies (reject collisions or
#     application super-user escalation).
#   - Redact diagnostic outputs before writing logs or reports.
#
# Trust boundary note: Protected files enforce least-privilege filesystem
# discipline on the host, but host root and Docker daemon administrators
# remain trusted entities.
# ==============================================================================

if [ -n "${_KIQ_SECURITY_SH_LOADED:-}" ]; then
    return 0 2>/dev/null || exit 0
fi
_KIQ_SECURITY_SH_LOADED=1

kiq_sec_secrets_root() {
    if [ -n "${KIQ_SECRETS_ROOT:-}" ]; then
        printf "%s\n" "$KIQ_SECRETS_ROOT"
    else
        printf "%s/secrets\n" "${KIQ_STATE_DIR:-${HOME}/.kiq}"
    fi
}

kiq_sec_env_secrets_dir() {
    local daemon_id="$1"
    local project="$2"
    local safe_daemon
    safe_daemon="$(printf "%s" "$daemon_id" | tr -cd 'A-Za-z0-9._-')"
    [ -z "$safe_daemon" ] && safe_daemon="unknown-daemon"
    printf "%s/%s/%s\n" "$(kiq_sec_secrets_root)" "$safe_daemon" "$project"
}

# Reject path traversal ('..') and symlinks on any path component within a root (EU22)
kiq_sec_assert_safe_path() {
    local target="$1"
    local expected_root="${2:-}"
    python3 -c '
import os, sys
target, root = sys.argv[1], sys.argv[2]
if not target or ".." in target.split(os.sep):
    print(f"Unsafe path traversal rejected: {target}", file=sys.stderr)
    sys.exit(1)
# Walk existing components and reject symlinks at target or beneath root
if os.path.islink(target):
    print(f"Symlink secret path rejected (fail-closed): {target}", file=sys.stderr)
    sys.exit(1)
if root:
    real_root = os.path.realpath(root)
    real_target = os.path.realpath(target)
    if real_target != real_root and not real_target.startswith(real_root + os.sep):
        print(f"Path escape outside secrets root rejected: {target} (root={root})", file=sys.stderr)
        sys.exit(1)
    # Also check intermediate components from root to target for symlinks
    rel = os.path.relpath(target, root)
    cur = root
    for comp in rel.split(os.sep):
        if comp in ("", "."):
            continue
        cur = os.path.join(cur, comp)
        if os.path.islink(cur):
            print(f"Symlink component rejected in secret path: {cur}", file=sys.stderr)
            sys.exit(1)
' "$target" "$expected_root"
}

# Validate restrictive permissions (no group-write or world permissions) on secret files/dirs (EU21)
kiq_sec_assert_permissions() {
    local target="$1"
    local kind="${2:-file}"
    python3 -c '
import os, stat, sys
path, kind = sys.argv[1], sys.argv[2]
if not os.path.exists(path):
    print(f"Required secret {kind} missing: {path}", file=sys.stderr)
    sys.exit(1)
if os.path.islink(path):
    print(f"Symlink rejected for secret {kind}: {path}", file=sys.stderr)
    sys.exit(1)
st = os.lstat(path)
mode = stat.S_IMODE(st.st_mode)
if kind == "dir" and not stat.S_ISDIR(st.st_mode):
    print(f"Expected directory for secret path: {path}", file=sys.stderr)
    sys.exit(1)
if kind == "file" and not stat.S_ISREG(st.st_mode):
    print(f"Expected regular file for secret path: {path}", file=sys.stderr)
    sys.exit(1)
# Reject world-readable/writable/executable (o+rwx) or group-writable (g+w)
if (mode & 0o027) != 0:
    print(f"Unsafe permissions {oct(mode)} on secret {kind} {path} (expected 0700 for dir or 0600/0640 for file)", file=sys.stderr)
    sys.exit(1)
' "$target" "$kind"
}

# Redact any password, secret, JAAS credential, SCRAM verifier, or PEM private key from stdin -> stdout (EU23)
kiq_sec_redact_stream() {
    python3 -c '
import re, sys
text = sys.stdin.read()
text = re.sub(
    r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----.*?-----END [A-Z0-9 ]*PRIVATE KEY-----",
    "-----BEGIN PRIVATE KEY-----\n[REDACTED]\n-----END PRIVATE KEY-----",
    text,
    flags=re.DOTALL,
)
patterns = [
    (r"(?i)(password\s*=\s*)(\"[^\"]*\"|\x27[^\x27]*\x27|[^\s;,\"'\'']+)", r"\1[REDACTED]"),
    (r"(?i)(saltedpassword\s*=\s*)([^\s,\]\"'\'']+)", r"\1[REDACTED]"),
    (r"(?i)(salt\s*=\s*)([^\s,\]\"'\'']+)", r"\1[REDACTED]"),
    (r"(?i)(user_[A-Za-z0-9._-]+\s*=\s*)(\"[^\"]*\"|\x27[^\x27]*\x27|[^\s;,]+)", r"\1[REDACTED]"),
    (r"(?i)((?:keystore|truststore|key)_password\s*[:=]\s*)([^\s,;]+)", r"\1[REDACTED]"),
    (r"(?i)(ssl\.(?:keystore|truststore|key)\.password\s*=\s*)([^\s]+)", r"\1[REDACTED]"),
]
for pat, repl in patterns:
    text = re.sub(pat, repl, text)
sys.stdout.write(text)
'
}

# Parse and validate declarative principals/namespace YAML policy (stdlib Python, zero third-party deps) (EU24).
# Prints canonical JSON to stdout on success; returns nonzero on any invalid identifier,
# prefix collision, or super-user escalation.
kiq_sec_parse_principals_policy() {
    local policy_file="$1"
    if [ ! -f "$policy_file" ] || [ ! -r "$policy_file" ]; then
        kiq_log_err "Principals policy file missing or unreadable: ${policy_file}"
        return 1
    fi
    python3 -c '
import json, re, sys

path = sys.argv[1]
with open(path) as f:
    lines = f.readlines()

data = {"schema_version": None, "system_principals": {}, "readiness_scope": {}, "applications": {}}
section = None
current_app = None

for idx, raw in enumerate(lines, 1):
    line = raw.split("#", 1)[0].rstrip()
    if not line.strip():
        continue
    indent = len(line) - len(line.lstrip(" "))
    stripped = line.strip()
    if indent == 0:
        if ":" not in stripped:
            print(f"Syntax error in {path}:{idx}: {stripped}", file=sys.stderr)
            sys.exit(1)
        k, v = [p.strip() for p in stripped.split(":", 1)]
        if k == "schema_version":
            data["schema_version"] = v
            section = None
        elif k in ("system_principals", "readiness_scope", "applications"):
            section = k
            current_app = None
        else:
            print(f"Unsupported top-level key {k!r} in {path}:{idx}", file=sys.stderr)
            sys.exit(1)
    elif indent == 2 and section in ("system_principals", "readiness_scope"):
        k, v = [p.strip() for p in stripped.split(":", 1)]
        data[section][k] = v.strip("\"\x27")
    elif indent == 2 and section == "applications":
        k, v = [p.strip() for p in stripped.split(":", 1)]
        if k in data["applications"]:
            print(f"Duplicate application {k!r} in {path}:{idx}", file=sys.stderr)
            sys.exit(1)
        current_app = k
        data["applications"][current_app] = {}
    elif indent == 4 and section == "applications" and current_app is not None:
        k, v = [p.strip() for p in stripped.split(":", 1)]
        data["applications"][current_app][k] = v.strip("\"\x27")
    else:
        print(f"Unsupported structure at {path}:{idx}: {stripped}", file=sys.stderr)
        sys.exit(1)

sv = data["schema_version"]
if str(sv) != "1":
    print(f"Unsupported principals policy schema_version: {sv!r}", file=sys.stderr)
    sys.exit(1)

id_re = re.compile(r"^[a-z0-9][a-z0-9._-]{1,48}$")
prefix_re = re.compile(r"^[a-z0-9][a-z0-9._-]{0,47}[.-]$")

required_sys = ("admin", "broker", "operator", "readiness", "monitor")
seen_principals = set()
sys_principals = data["system_principals"]
for role in required_sys:
    p = sys_principals.get(role, "")
    if not id_re.match(p):
        print(f"Invalid system principal for role {role!r}: {p!r}", file=sys.stderr)
        sys.exit(1)
    if p in seen_principals:
        print(f"Duplicate system principal {p!r}", file=sys.stderr)
        sys.exit(1)
    seen_principals.add(p)

rs = data["readiness_scope"]
for rk in ("topic_prefix", "consumer_group_prefix"):
    rv = rs.get(rk, "")
    if not prefix_re.match(rv):
        print(f"Invalid readiness_scope.{rk}: {rv!r}", file=sys.stderr)
        sys.exit(1)

apps = data["applications"]
if not apps:
    print("Principals policy must define at least one application namespace", file=sys.stderr)
    sys.exit(1)

topic_prefixes = [rs["topic_prefix"]]
group_prefixes = [rs["consumer_group_prefix"]]
tx_prefixes = []

for app_name, cfg in apps.items():
    if not id_re.match(app_name):
        print(f"Invalid application identifier: {app_name!r}", file=sys.stderr)
        sys.exit(1)
    if cfg.get("super_user", "").lower() == "true":
        print(f"Application {app_name!r} may NOT request super_user privileges", file=sys.stderr)
        sys.exit(1)
    prod = cfg.get("producer_principal") or f"{app_name}-producer"
    cons = cfg.get("consumer_principal") or f"{app_name}-consumer"
    for p in (prod, cons):
        if not id_re.match(p):
            print(f"Invalid application principal {p!r} for {app_name!r}", file=sys.stderr)
            sys.exit(1)
        if p in seen_principals:
            print(f"Principal collision detected: {p!r}", file=sys.stderr)
            sys.exit(1)
        seen_principals.add(p)
    cfg["producer_principal"] = prod
    cfg["consumer_principal"] = cons

    tp = cfg.get("topic_prefix", "")
    gp = cfg.get("consumer_group_prefix", "")
    txp = cfg.get("transactional_id_prefix", "")
    for pname, pval in (("topic_prefix", tp), ("consumer_group_prefix", gp), ("transactional_id_prefix", txp)):
        if not prefix_re.match(pval):
            print(f"Invalid {pname} {pval!r} for {app_name!r} (must match ^[a-z0-9][a-z0-9._-]*[.-]$)", file=sys.stderr)
            sys.exit(1)
    for existing in topic_prefixes:
        if tp.startswith(existing) or existing.startswith(tp):
            print(f"Topic prefix collision: {tp!r} overlaps {existing!r}", file=sys.stderr)
            sys.exit(1)
    for existing in group_prefixes:
        if gp.startswith(existing) or existing.startswith(gp):
            print(f"Consumer group prefix collision: {gp!r} overlaps {existing!r}", file=sys.stderr)
            sys.exit(1)
    for existing in tx_prefixes:
        if txp.startswith(existing) or existing.startswith(txp):
            print(f"Transactional ID prefix collision: {txp!r} overlaps {existing!r}", file=sys.stderr)
            sys.exit(1)
    topic_prefixes.append(tp)
    group_prefixes.append(gp)
    tx_prefixes.append(txp)

print(json.dumps(data, sort_keys=True))
' "$policy_file"
}

# Build OpenSSL SAN extension string for a node (handles DNS hostnames AND IPv4/IPv6 SANs accurately)
_kiq_sec_build_san_line() {
    local service="$1"
    local external_host="${2:-}"
    python3 -c '
import ipaddress, sys
svc, ext = sys.argv[1], sys.argv[2]
entries = [f"DNS:{svc}", "DNS:localhost", "IP:127.0.0.1"]
if ext:
    try:
        ipaddress.ip_address(ext)
        item = f"IP:{ext}"
    except ValueError:
        item = f"DNS:{ext}"
    if item not in entries:
        entries.append(item)
print(",".join(entries))
' "$service" "$external_host"
}

# Generate environment-scoped CA, per-node certs + PKCS12 keystores/truststores,
# SCRAM-SHA-512 passwords, salted bootstrap-scram.args, JAAS files, and client
# properties strictly under secrets_dir (mode 0700 dirs, 0600 files).
# NEVER silently regenerates an established CA unless replace_certs=true (EU19).
kiq_sec_generate_environment_material() {
    local secrets_dir="$1"
    local daemon_id="$2"
    local project="$3"
    local replace_certs="${4:-false}"
    local policy_json="$5"

    if ! command -v openssl >/dev/null 2>&1; then
        kiq_log_err "OpenSSL binary not found; cannot generate TLS certificates"
        return 1
    fi

    kiq_sec_assert_safe_path "$secrets_dir" "$(kiq_sec_secrets_root)" || return 1

    # Protect established CA from silent regeneration on normal restart/re-init (EU19)
    if [ -f "${secrets_dir}/ca/ca.crt" ] && [ -f "${secrets_dir}/ca/ca.key" ] && [ "$replace_certs" != "true" ]; then
        kiq_sec_validate_environment_security "$secrets_dir" "$daemon_id" "$project" || return 1
        return 0
    fi

    umask 077
    mkdir -p -m 0700 "${secrets_dir}/ca" "${secrets_dir}/nodes" "${secrets_dir}/clients" "${secrets_dir}/credentials"

    # Generate CA only if absent (even --replace-certs preserves established CA unless CA itself is absent)
    if [ ! -f "${secrets_dir}/ca/ca.crt" ] || [ ! -f "${secrets_dir}/ca/ca.key" ]; then
        if ! openssl req -x509 -newkey rsa:2048 -nodes \
            -keyout "${secrets_dir}/ca/ca.key" \
            -out "${secrets_dir}/ca/ca.crt" \
            -days "${KIQ_TLS_CERT_DAYS:-365}" \
            -subj "/CN=kiq-ca-${project}/O=KIQ/OU=${ENVIRONMENT:-custom}" \
            -addext "basicConstraints=critical,CA:TRUE" \
            -addext "keyUsage=critical,keyCertSign,cRLSign" >/dev/null 2>&1; then
            kiq_log_err "Failed to generate environment CA certificate"
            return 1
        fi
        chmod 600 "${secrets_dir}/ca/ca.key" "${secrets_dir}/ca/ca.crt"
    fi

    # Generate or reuse stable store passwords and principal SCRAM passwords (never overwrite existing passwords!)
    local creds_json_file="${secrets_dir}/credentials/principals.secret.json"
    python3 -c '
import base64, hashlib, json, os, secrets, sys

creds_path, policy_str = sys.argv[1:3]
policy = json.loads(policy_str)

existing = {}
if os.path.exists(creds_path):
    with open(creds_path) as f:
        existing = json.load(f)

if not existing.get("store_password"):
    existing["store_password"] = secrets.token_urlsafe(24)

principals = existing.setdefault("principals", {})
all_users = list(policy["system_principals"].values())
for cfg in policy["applications"].values():
    all_users.append(cfg["producer_principal"])
    all_users.append(cfg["consumer_principal"])

for u in all_users:
    if u not in principals:
        pw = secrets.token_urlsafe(24)
        salt_bytes = secrets.token_bytes(24)
        iterations = 8192
        salted = hashlib.pbkdf2_hmac("sha512", pw.encode("utf-8"), salt_bytes, iterations)
        principals[u] = {
            "password": pw,
            "iterations": iterations,
            "salt_b64": base64.b64encode(salt_bytes).decode("ascii"),
            "salted_password_b64": base64.b64encode(salted).decode("ascii"),
        }

tmp = f"{creds_path}.tmp.{os.getpid()}"
fd = os.open(tmp, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
with os.fdopen(fd, "w") as f:
    json.dump(existing, f, indent=2, sort_keys=True)
    f.write("\n")
    f.flush()
    os.fsync(f.fileno())
os.replace(tmp, creds_path)
' "$creds_json_file" "$policy_json" || return 1

    # Read store password via file (avoid exposing on ps argv where possible via -passout file:...)
    local store_pass_file="${secrets_dir}/credentials/store.pass"
    python3 -c '
import json, os, sys
with open(sys.argv[1]) as f:
    pw = json.load(f)["store_password"]
fd = os.open(sys.argv[2], os.O_CREAT | os.O_TRUNC | os.O_WRONLY, 0o600)
with os.fdopen(fd, "w") as out:
    out.write(pw + "\n")
' "$creds_json_file" "$store_pass_file" || return 1

    # Generate shared truststore (PKCS12 containing ONLY CA cert; uses OpenSSL pkcs12 or keytool)
    local truststore_p12="${secrets_dir}/clients/truststore.p12"
    rm -f "$truststore_p12"
    if command -v keytool >/dev/null 2>&1; then
        local spw
        spw="$(cat "$store_pass_file")"
        if ! printf "%s\n%s\n" "$spw" "$spw" | keytool -importcert -noprompt \
            -alias kiq-ca \
            -file "${secrets_dir}/ca/ca.crt" \
            -keystore "$truststore_p12" \
            -storetype PKCS12 >/dev/null 2>&1; then
            kiq_log_err "Failed to build PKCS12 truststore with keytool"
            return 1
        fi
    else
        # OpenSSL fallback PKCS12 truststore (CA cert only, nokeys)
        if ! openssl pkcs12 -export -nokeys -cacerts \
            -in "${secrets_dir}/ca/ca.crt" \
            -out "$truststore_p12" \
            -name "kiq-ca" \
            -passout "file:${store_pass_file}" >/dev/null 2>&1; then
            kiq_log_err "Failed to build PKCS12 truststore with openssl"
            return 1
        fi
    fi
    chmod 600 "$truststore_p12"

    # Generate per-node certs, PKCS12 keystores, credential files, JAAS, and bootstrap-scram.args
    local node_specs="
kafka-controller-1:
kafka-controller-2:
kafka-controller-3:
kafka-1:${EXTERNAL_KAFKA_1_HOST:-localhost}
kafka-2:${EXTERNAL_KAFKA_2_HOST:-localhost}
kafka-3:${EXTERNAL_KAFKA_3_HOST:-localhost}
kiq-admin:
"
    local spec node ext_host node_dir san_line ext_cfg
    for spec in $node_specs; do
        node="${spec%%:*}"
        ext_host="${spec#*:}"
        node_dir="${secrets_dir}/nodes/${node}"
        mkdir -p -m 0700 "$node_dir"
        san_line="$(_kiq_sec_build_san_line "$node" "$ext_host")"
        ext_cfg="${node_dir}/ext.cnf"
        cat > "$ext_cfg" <<EOF
basicConstraints=CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth,clientAuth
subjectAltName=${san_line}
EOF
        if ! openssl req -newkey rsa:2048 -nodes \
            -keyout "${node_dir}/${node}.key" \
            -out "${node_dir}/${node}.csr" \
            -subj "/CN=${node}/O=KIQ/OU=${project}" >/dev/null 2>&1; then
            kiq_log_err "Failed to generate CSR for '${node}'"
            return 1
        fi
        if ! openssl x509 -req \
            -in "${node_dir}/${node}.csr" \
            -CA "${secrets_dir}/ca/ca.crt" \
            -CAkey "${secrets_dir}/ca/ca.key" \
            -CAcreateserial \
            -out "${node_dir}/${node}.crt" \
            -days "${KIQ_TLS_CERT_DAYS:-365}" \
            -extfile "$ext_cfg" >/dev/null 2>&1; then
            kiq_log_err "Failed to sign certificate for '${node}'"
            return 1
        fi
        if ! openssl pkcs12 -export \
            -in "${node_dir}/${node}.crt" \
            -inkey "${node_dir}/${node}.key" \
            -certfile "${secrets_dir}/ca/ca.crt" \
            -name "$node" \
            -out "${node_dir}/kafka.keystore.p12" \
            -passout "file:${store_pass_file}" >/dev/null 2>&1; then
            kiq_log_err "Failed to export PKCS12 keystore for '${node}'"
            return 1
        fi
        cp "$truststore_p12" "${node_dir}/kafka.truststore.p12"
        cp "$store_pass_file" "${node_dir}/keystore_creds"
        cp "$store_pass_file" "${node_dir}/key_creds"
        cp "$store_pass_file" "${node_dir}/truststore_creds"
        rm -f "${node_dir}/${node}.csr" "$ext_cfg"
        chmod 600 "${node_dir}/${node}.key" "${node_dir}/${node}.crt" \
            "${node_dir}/kafka.keystore.p12" "${node_dir}/kafka.truststore.p12" \
            "${node_dir}/keystore_creds" "${node_dir}/key_creds" "${node_dir}/truststore_creds"
    done

    # Generate per-node JAAS, controller-admin.properties, broker-admin.properties,
    # pre-salted bootstrap-scram.args, and client properties files (mode 0600)
    python3 -c '
import json, os, sys

secrets_dir, creds_path, policy_str = sys.argv[1:4]
with open(creds_path) as f:
    creds = json.load(f)
policy = json.loads(policy_str)
spw = creds["store_password"]
principals = creds["principals"]
sys_p = policy["system_principals"]
broker_u = sys_p["broker"]
broker_pw = principals[broker_u]["password"]
admin_u = sys_p["admin"]
admin_pw = principals[admin_u]["password"]

def write_secret(path, content):
    fd = os.open(path, os.O_CREAT | os.O_TRUNC | os.O_WRONLY, 0o600)
    with os.fdopen(fd, "w") as f:
        f.write(content)

# Pre-salted SCRAM-SHA-512 bootstrap records (no plaintext passwords!)
scram_lines = []
for u in (broker_u, admin_u):
    rec = principals[u]
    iters = rec["iterations"]
    salt_b64 = rec["salt_b64"]
    salted_b64 = rec["salted_password_b64"]
    scram_lines.append(
        f"SCRAM-SHA-512=[name={u},iterations={iters},salt={salt_b64},saltedpassword={salted_b64}]"
    )
scram_content = "\n".join(scram_lines) + "\n"

# Controller mTLS admin properties (runs inside controller containers)
ctrl_props = (
    "security.protocol=SSL\n"
    "ssl.keystore.type=PKCS12\n"
    "ssl.keystore.location=/etc/kafka/secrets/kafka.keystore.p12\n"
    f"ssl.keystore.password={spw}\n"
    f"ssl.key.password={spw}\n"
    "ssl.truststore.type=PKCS12\n"
    "ssl.truststore.location=/etc/kafka/secrets/kafka.truststore.p12\n"
    f"ssl.truststore.password={spw}\n"
    "ssl.endpoint.identification.algorithm=HTTPS\n"
    "ssl.enabled.protocols=TLSv1.3,TLSv1.2\n"
)

for ctrl in ("kafka-controller-1", "kafka-controller-2", "kafka-controller-3"):
    nd = os.path.join(secrets_dir, "nodes", ctrl)
    write_secret(os.path.join(nd, "controller-admin.properties"), ctrl_props)
    write_secret(os.path.join(nd, "bootstrap-scram.args"), scram_content)

# Broker JAAS + internal admin/readiness client properties (runs inside broker containers)
jaas_content = (
    "KafkaServer {\n"
    "    org.apache.kafka.common.security.scram.ScramLoginModule required\n"
    f"    username=\"{broker_u}\"\n"
    f"    password=\"{broker_pw}\";\n"
    "};\n"
)

def sasl_client_props(username, password, truststore_path):
    return (
        "security.protocol=SASL_SSL\n"
        "sasl.mechanism=SCRAM-SHA-512\n"
        f"sasl.jaas.config=org.apache.kafka.common.security.scram.ScramLoginModule required username=\"{username}\" password=\"{password}\";\n"
        "ssl.truststore.type=PKCS12\n"
        f"ssl.truststore.location={truststore_path}\n"
        f"ssl.truststore.password={spw}\n"
        "ssl.endpoint.identification.algorithm=HTTPS\n"
        "ssl.enabled.protocols=TLSv1.3,TLSv1.2\n"
    )

broker_admin_props = sasl_client_props(admin_u, admin_pw, "/etc/kafka/secrets/kafka.truststore.p12")
readiness_u = sys_p["readiness"]
readiness_props = sasl_client_props(readiness_u, principals[readiness_u]["password"], "/etc/kafka/secrets/kafka.truststore.p12")

for brk in ("kafka-1", "kafka-2", "kafka-3"):
    nd = os.path.join(secrets_dir, "nodes", brk)
    write_secret(os.path.join(nd, "broker_jaas.conf"), jaas_content)
    write_secret(os.path.join(nd, "broker-admin.properties"), broker_admin_props)
    write_secret(os.path.join(nd, "readiness-client.properties"), readiness_props)
    write_secret(os.path.join(nd, "bootstrap-scram.args"), scram_content)

# Host/external client properties for every defined principal
clients_dir = os.path.join(secrets_dir, "clients")
host_ts = os.path.join(clients_dir, "truststore.p12")
for u, rec in principals.items():
    write_secret(os.path.join(clients_dir, f"{u}.properties"), sasl_client_props(u, rec["password"], host_ts))
    # Also container-mount variant using /kiq-client-secrets/truststore.p12
    write_secret(os.path.join(clients_dir, f"{u}.container.properties"), sasl_client_props(u, rec["password"], "/kiq-client-secrets/truststore.p12"))
' "$secrets_dir" "$creds_json_file" "$policy_json" || return 1

    # Record non-secret tls-metadata.json (fingerprints, subjects, SANs, expiration — ZERO secrets!)
    python3 -c '
import json, os, subprocess, sys, time

secrets_dir, daemon_id, proj, env_name = sys.argv[1:5]

def cert_info(cert_path):
    fp = subprocess.check_output(
        ["openssl", "x509", "-in", cert_path, "-noout", "-fingerprint", "-sha256"],
        text=True,
    ).strip().split("=", 1)[-1]
    end_s = subprocess.check_output(
        ["openssl", "x509", "-in", cert_path, "-noout", "-enddate"],
        text=True,
    ).strip().split("=", 1)[-1]
    subj = subprocess.check_output(
        ["openssl", "x509", "-in", cert_path, "-noout", "-subject"],
        text=True,
    ).strip()
    return {"sha256_fingerprint": fp, "not_after": end_s, "subject": subj}

meta = {
    "schema_version": 1,
    "docker_daemon_id": daemon_id,
    "compose_project": proj,
    "environment_name": env_name,
    "generated_at_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
    "ca": cert_info(os.path.join(secrets_dir, "ca", "ca.crt")),
    "nodes": {},
}
for node in ("kafka-controller-1", "kafka-controller-2", "kafka-controller-3", "kafka-1", "kafka-2", "kafka-3", "kiq-admin"):
    meta["nodes"][node] = cert_info(os.path.join(secrets_dir, "nodes", node, f"{node}.crt"))

meta_path = os.path.join(secrets_dir, "tls-metadata.json")
fd = os.open(meta_path, os.O_CREAT | os.O_TRUNC | os.O_WRONLY, 0o600)
with os.fdopen(fd, "w") as f:
    json.dump(meta, f, indent=2, sort_keys=True)
    f.write("\n")
' "$secrets_dir" "$daemon_id" "$project" "${ENVIRONMENT:-custom}" || return 1

    return 0
}

# Fail-closed validation of all TLS certificates, keys, trust chains, SANs, expiry,
# permissions, symlink hygiene, and environment binding (EU15-EU22).
kiq_sec_validate_environment_security() {
    local secrets_dir="$1"
    local daemon_id="$2"
    local project="$3"

    if [ ! -d "$secrets_dir" ]; then
        kiq_log_err "Security material missing for project '${project}': directory '${secrets_dir}' does not exist. Run './scripts/security-bootstrap.sh --init'."
        return 1
    fi

    kiq_sec_assert_safe_path "$secrets_dir" "$(kiq_sec_secrets_root)" || return 1
    kiq_sec_assert_permissions "$secrets_dir" "dir" || return 1

    local ca_crt="${secrets_dir}/ca/ca.crt"
    local ca_key="${secrets_dir}/ca/ca.key"
    kiq_sec_assert_safe_path "$ca_crt" "$secrets_dir" || return 1
    kiq_sec_assert_safe_path "$ca_key" "$secrets_dir" || return 1
    kiq_sec_assert_permissions "$ca_crt" "file" || return 1
    kiq_sec_assert_permissions "$ca_key" "file" || return 1

    # Verify environment binding metadata (prevent accidental cross-env security reuse unless opted in)
    local meta_file="${secrets_dir}/tls-metadata.json"
    if [ -f "$meta_file" ] && [ "${KIQ_ALLOW_SHARED_CERTS:-false}" != "true" ]; then
        python3 -c '
import json, sys
path, exp_daemon, exp_proj = sys.argv[1:4]
with open(path) as f:
    d = json.load(f)
did = d.get("docker_daemon_id")
proj = d.get("compose_project")
if did != exp_daemon or proj != exp_proj:
    print(f"Cross-environment security material reuse rejected: metadata bound to ({did}, {proj}), current ({exp_daemon}, {exp_proj})", file=sys.stderr)
    sys.exit(1)
' "$meta_file" "$daemon_id" "$project" || return 1
    fi

    local min_valid_secs=$(( ${KIQ_TLS_MIN_VALID_DAYS:-14} * 86400 ))
    # Validate CA cert is valid X.509 and not expired
    if ! openssl x509 -in "$ca_crt" -noout >/dev/null 2>&1; then
        kiq_log_err "Invalid CA certificate: ${ca_crt}"
        return 1
    fi
    if ! openssl x509 -in "$ca_crt" -checkend "$min_valid_secs" -noout >/dev/null 2>&1; then
        kiq_log_err "CA certificate is expired or expires within ${KIQ_TLS_MIN_VALID_DAYS:-14} days: ${ca_crt}"
        return 1
    fi

    local node_specs="
kafka-controller-1:
kafka-controller-2:
kafka-controller-3:
kafka-1:${EXTERNAL_KAFKA_1_HOST:-localhost}
kafka-2:${EXTERNAL_KAFKA_2_HOST:-localhost}
kafka-3:${EXTERNAL_KAFKA_3_HOST:-localhost}
kiq-admin:
"
    local spec node ext_host node_dir crt key
    for spec in $node_specs; do
        node="${spec%%:*}"
        ext_host="${spec#*:}"
        node_dir="${secrets_dir}/nodes/${node}"
        crt="${node_dir}/${node}.crt"
        key="${node_dir}/${node}.key"

        kiq_sec_assert_safe_path "$node_dir" "$secrets_dir" || return 1
        kiq_sec_assert_permissions "$node_dir" "dir" || return 1
        kiq_sec_assert_safe_path "$crt" "$secrets_dir" || return 1
        kiq_sec_assert_safe_path "$key" "$secrets_dir" || return 1
        kiq_sec_assert_permissions "$crt" "file" || return 1
        kiq_sec_assert_permissions "$key" "file" || return 1
        kiq_sec_assert_permissions "${node_dir}/kafka.keystore.p12" "file" || return 1
        kiq_sec_assert_permissions "${node_dir}/kafka.truststore.p12" "file" || return 1
        kiq_sec_assert_permissions "${node_dir}/keystore_creds" "file" || return 1
        kiq_sec_assert_permissions "${node_dir}/truststore_creds" "file" || return 1

        # 1. Valid X.509 certificate
        if ! openssl x509 -in "$crt" -noout >/dev/null 2>&1; then
            kiq_log_err "Invalid X.509 certificate for '${node}': ${crt}"
            return 1
        fi
        # 2. Expiration / minimum remaining validity check (EU16)
        if ! openssl x509 -in "$crt" -checkend "$min_valid_secs" -noout >/dev/null 2>&1; then
            kiq_log_err "Certificate expired or below minimum remaining lifetime (${KIQ_TLS_MIN_VALID_DAYS:-14}d) for '${node}': ${crt}"
            return 1
        fi
        # 3. Trust chain verification against environment CA (EU15)
        if ! openssl verify -CAfile "$ca_crt" "$crt" >/dev/null 2>&1; then
            kiq_log_err "Certificate trust chain verification failed for '${node}' against '${ca_crt}'"
            return 1
        fi
        # 4. Certificate / private key public-key match (EU18)
        local crt_pub key_pub
        crt_pub="$(openssl x509 -in "$crt" -pubkey -noout 2>/dev/null || true)"
        key_pub="$(openssl pkey -in "$key" -pubout 2>/dev/null || true)"
        if [ -z "$crt_pub" ] || [ -z "$key_pub" ] || [ "$crt_pub" != "$key_pub" ]; then
            kiq_log_err "Certificate and private key mismatch for '${node}' (${crt} vs ${key})"
            return 1
        fi
        # 5. Required DNS & external advertised host/IP SAN verification (EU17)
        local san_text
        san_text="$(openssl x509 -in "$crt" -noout -ext subjectAltName 2>/dev/null || true)"
        if ! python3 -c '
import ipaddress, sys
san_text, node, ext_host = sys.argv[1:4]
required = [f"DNS:{node}"]
if ext_host:
    try:
        ipaddress.ip_address(ext_host)
        required.append(f"IP Address:{ext_host}")
    except ValueError:
        required.append(f"DNS:{ext_host}")
for req in required:
    # OpenSSL prints "IP Address:1.2.3.4" or "DNS:foo"
    if req not in san_text:
        print(f"Certificate SAN mismatch for {node}: missing required SAN {req!r} in ({san_text.strip()})", file=sys.stderr)
        sys.exit(1)
' "$san_text" "$node" "$ext_host"; then
            return 1
        fi
    done

    # Verify required broker/controller client configs exist with restrictive permissions
    local ctrl brk
    for ctrl in kafka-controller-1 kafka-controller-2 kafka-controller-3; do
        kiq_sec_assert_permissions "${secrets_dir}/nodes/${ctrl}/controller-admin.properties" "file" || return 1
        kiq_sec_assert_permissions "${secrets_dir}/nodes/${ctrl}/bootstrap-scram.args" "file" || return 1
    done
    for brk in kafka-1 kafka-2 kafka-3; do
        kiq_sec_assert_permissions "${secrets_dir}/nodes/${brk}/broker_jaas.conf" "file" || return 1
        kiq_sec_assert_permissions "${secrets_dir}/nodes/${brk}/broker-admin.properties" "file" || return 1
        kiq_sec_assert_permissions "${secrets_dir}/nodes/${brk}/readiness-client.properties" "file" || return 1
        kiq_sec_assert_permissions "${secrets_dir}/nodes/${brk}/bootstrap-scram.args" "file" || return 1
    done

    return 0
}
