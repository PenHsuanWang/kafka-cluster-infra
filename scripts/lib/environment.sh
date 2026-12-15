#!/usr/bin/env bash
# ==============================================================================
# KIQ-PR03 Environment Identity & Manifest Management (WP03.1, WP03.2)
#
# Persists authoritative non-secret environment identity outside Git under:
#   ${KIQ_STATE_DIR:-$HOME/.kiq}/environments/<daemon_id>/<project>.json
#
# Guarantees:
#   - ZERO secrets ever persisted in environment manifests.
#   - Rejects relabeling an existing environment (e.g., integration -> resilience-lab)
#     via shell overrides.
#   - Rejects silently downgrading an established sasl_ssl environment to plaintext.
#   - Rejects foreign daemon_id, foreign repo_root, foreign runtime_mode, or
#     conflicting Kafka Cluster ID.
#   - Detects cross-environment network/port allocation collisions across active
#     manifests on the same Docker daemon.
#   - Preserves safe compatibility for legacy deployments lacking an environment
#     manifest (never silently adopts or reassigns legacy ownership).
# ==============================================================================

if [ -n "${_KIQ_ENVIRONMENT_SH_LOADED:-}" ]; then
    return 0 2>/dev/null || exit 0
fi
_KIQ_ENVIRONMENT_SH_LOADED=1

kiq_env_manifest_dir() {
    local daemon_id="$1"
    local base="${KIQ_STATE_DIR:-${HOME}/.kiq}"
    printf "%s/environments/%s\n" "$base" "$daemon_id"
}

kiq_env_manifest_file() {
    local daemon_id="$1"
    local project="$2"
    printf "%s/%s.json\n" "$(kiq_env_manifest_dir "$daemon_id")" "$project"
}

# Validate an existing environment manifest against active runtime configuration.
# Rejects: malformed JSON, unreadable/non-regular file, foreign daemon_id,
# foreign project, foreign repo_root, foreign runtime_mode, environment_name
# relabeling, security_mode downgrade/mismatch, fault_policy mismatch, or
# Cluster ID mismatch (EU06, EU07, EU08).
kiq_env_validate_manifest() {
    local manifest_file="$1"
    local daemon_id="$2"
    local expected_cluster_id="${3:-}"

    if [ ! -e "$manifest_file" ] && [ ! -L "$manifest_file" ]; then
        kiq_log_err "Environment manifest missing: ${manifest_file}"
        return 1
    fi
    if [ -L "$manifest_file" ] || [ ! -f "$manifest_file" ] || [ ! -r "$manifest_file" ]; then
        kiq_log_err "Environment manifest is unreadable, symlinked, or not a regular file: ${manifest_file}"
        return 1
    fi

    local env_label="${ENVIRONMENT:-default}"
    python3 -c '
import json, sys

(
    path, exp_daemon, exp_proj, exp_root, exp_rt,
    exp_env, exp_sec, exp_fp, exp_cid
) = sys.argv[1:10]

try:
    with open(path) as f:
        d = json.load(f)
except Exception as exc:
    print(f"invalid environment manifest JSON ({path}): {exc}", file=sys.stderr)
    sys.exit(1)

if not isinstance(d, dict) or d.get("schema_version") != 1:
    print(f"unsupported or malformed environment manifest schema ({path})", file=sys.stderr)
    sys.exit(1)

for req in ("environment_id", "environment_name", "runtime_mode", "compose_project",
            "docker_daemon_id", "repo_root", "security_mode", "fault_policy", "state"):
    if not isinstance(d.get(req), str) or not d.get(req).strip():
        print(f"environment manifest missing required field {req!r} ({path})", file=sys.stderr)
        sys.exit(1)

found_did = d["docker_daemon_id"]
if found_did != exp_daemon:
    print(f"foreign daemon identity in environment manifest: expected {exp_daemon}, found {found_did}", file=sys.stderr)
    sys.exit(1)
found_proj = d["compose_project"]
if found_proj != exp_proj:
    print(f"project mismatch in environment manifest: expected {exp_proj}, found {found_proj}", file=sys.stderr)
    sys.exit(1)
found_root = d["repo_root"]
if found_root != exp_root:
    print(f"repository checkout mismatch in environment manifest: expected {exp_root}, found {found_root}", file=sys.stderr)
    sys.exit(1)
found_rt = d["runtime_mode"]
if found_rt != exp_rt:
    print(f"Cross-mode environment conflict: manifest runtime_mode={found_rt} != requested {exp_rt}", file=sys.stderr)
    sys.exit(1)

rec_env = d["environment_name"]
if exp_env and exp_env != "default" and rec_env != exp_env:
    print(f"Environment relabeling rejected: existing environment is {rec_env!r}, cannot relabel as {exp_env!r}", file=sys.stderr)
    sys.exit(1)

rec_sec = d["security_mode"]
if rec_sec == "sasl_ssl" and exp_sec != "sasl_ssl":
    print(f"Security downgrade rejected: existing environment requires security_mode={rec_sec!r}, refused {exp_sec!r}", file=sys.stderr)
    sys.exit(1)
if exp_sec and rec_sec != exp_sec:
    print(f"Security mode mismatch: existing environment uses {rec_sec!r}, requested {exp_sec!r}", file=sys.stderr)
    sys.exit(1)

rec_fp = d["fault_policy"]
if exp_env and exp_env != "default" and exp_fp and rec_fp != exp_fp:
    print(f"Fault policy mismatch/relabeling rejected: manifest has {rec_fp!r}, requested {exp_fp!r}", file=sys.stderr)
    sys.exit(1)

rec_cid = d.get("cluster_id") or ""
if exp_cid and rec_cid and rec_cid != exp_cid:
    print(f"Foreign Cluster ID rejected: manifest expects {rec_cid!r}, observed/requested {exp_cid!r}", file=sys.stderr)
    sys.exit(1)
' "$manifest_file" "$daemon_id" "$COMPOSE_PROJECT_NAME" "$KIQ_REPO_ROOT" "$KAFKA_RUNTIME" \
  "$env_label" "$KAFKA_SECURITY_MODE" "$ENVIRONMENT_FAULT_POLICY" "$expected_cluster_id"
}

# Check for cross-environment subnet or published port collisions across active
# environment manifests on the same Docker daemon (EU09, EU11, EU12).
kiq_env_check_cross_env_collisions() {
    local daemon_id="$1"
    local current_project="$2"
    local env_dir
    env_dir="$(kiq_env_manifest_dir "$daemon_id")"
    if [ ! -d "$env_dir" ]; then
        return 0
    fi

    local my_ports="${EXTERNAL_KAFKA_1_PORT} ${EXTERNAL_KAFKA_2_PORT} ${EXTERNAL_KAFKA_3_PORT}"
    if [ "${KAFKA_SECURITY_MODE:-plaintext}" = "plaintext" ]; then
        my_ports="${my_ports} ${KAFKA_1_JMX_HOST_PORT} ${KAFKA_2_JMX_HOST_PORT} ${KAFKA_3_JMX_HOST_PORT} ${KAFKA_UI_HOST_PORT} ${JMX_EXPORTER_HOST_PORT}"
    fi

    python3 -c '
import glob, ipaddress, json, os, sys

env_dir, cur_proj, cur_subnet, cur_ports_str = sys.argv[1:5]
cur_net = ipaddress.ip_network(cur_subnet, strict=False)
cur_ports = set(int(p) for p in cur_ports_str.split() if p.isdigit())

for path in sorted(glob.glob(os.path.join(env_dir, "*.json"))):
    try:
        with open(path) as f:
            d = json.load(f)
    except Exception:
        continue
    if not isinstance(d, dict):
        continue
    other_proj = d.get("compose_project") or ""
    if not other_proj or other_proj == cur_proj:
        continue
    other_subnet = d.get("subnet") or ""
    if other_subnet:
        try:
            other_net = ipaddress.ip_network(other_subnet, strict=False)
            if cur_net.overlaps(other_net):
                print(f"Cross-environment subnet overlap: {cur_proj} ({cur_subnet}) overlaps {other_proj} ({other_subnet})", file=sys.stderr)
                sys.exit(1)
        except ValueError:
            pass
    other_ports = set(int(p) for p in (d.get("published_ports") or []) if isinstance(p, int) or str(p).isdigit())
    overlap = sorted(cur_ports.intersection(other_ports))
    if overlap:
        print(f"Cross-environment published port conflict: {cur_proj} collides with {other_proj} on port(s) {overlap}", file=sys.stderr)
        sys.exit(1)
' "$env_dir" "$current_project" "$SUBNET" "$my_ports"
}

# Create or verify the persistent environment manifest (under active lifecycle lock).
# Legacy deployments without ENVIRONMENT set and without an existing manifest keep
# their backward-compatible path (no silent adoption).
kiq_env_prepare_manifest() {
    local daemon_id="$1"
    local expected_cluster_id="${2:-}"
    local manifest_file
    manifest_file="$(kiq_env_manifest_file "$daemon_id" "$COMPOSE_PROJECT_NAME")"
    KIQ_ENV_MANIFEST_FILE="$manifest_file"
    export KIQ_ENV_MANIFEST_FILE

    # If a manifest already exists for this (daemon, project), ALWAYS validate it
    # even if ENVIRONMENT was omitted (prevents relabeling or silent security downgrade!)
    if [ -e "$manifest_file" ] || [ -L "$manifest_file" ]; then
        kiq_env_validate_manifest "$manifest_file" "$daemon_id" "$expected_cluster_id" || return 1
        return 0
    fi

    # Legacy compatibility: if no named ENVIRONMENT and plaintext mode, do not force manifest creation
    if [ -z "${ENVIRONMENT:-}" ] && [ "${KAFKA_SECURITY_MODE:-plaintext}" = "plaintext" ]; then
        return 0
    fi

    # Verify no cross-environment subnet/port conflict with sibling environments on same daemon
    kiq_env_check_cross_env_collisions "$daemon_id" "$COMPOSE_PROJECT_NAME" || return 1

    local env_dir
    env_dir="$(kiq_env_manifest_dir "$daemon_id")"
    if ! mkdir -p -m 0700 "$env_dir" 2>/dev/null; then
        kiq_log_err "Failed to create environment manifest directory '${env_dir}'"
        return 1
    fi

    local env_name="${ENVIRONMENT:-custom}"
    local pub_ports="${EXTERNAL_KAFKA_1_PORT} ${EXTERNAL_KAFKA_2_PORT} ${EXTERNAL_KAFKA_3_PORT}"
    if [ "${KAFKA_SECURITY_MODE:-plaintext}" = "plaintext" ]; then
        pub_ports="${pub_ports} ${KAFKA_1_JMX_HOST_PORT} ${KAFKA_2_JMX_HOST_PORT} ${KAFKA_3_JMX_HOST_PORT} ${KAFKA_UI_HOST_PORT} ${JMX_EXPORTER_HOST_PORT}"
    fi

    python3 -c '
import json, os, secrets, sys, time

(
    path, daemon_id, proj, repo_root, rt_mode, env_name,
    sec_mode, fault_policy, subnet, net_name, vol_keys_s, pub_ports_s, cid
) = sys.argv[1:14]

now = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
record = {
    "schema_version": 1,
    "environment_id": f"env-{secrets.token_hex(8)}",
    "environment_name": env_name,
    "runtime_mode": rt_mode,
    "compose_project": proj,
    "docker_daemon_id": daemon_id,
    "repo_root": repo_root,
    "cluster_id": cid,
    "security_mode": sec_mode,
    "fault_policy": fault_policy,
    "subnet": subnet,
    "network_name": net_name,
    "published_ports": sorted(set(int(p) for p in pub_ports_s.split() if p.isdigit())),
    "volume_keys": vol_keys_s.split(),
    "state": "initializing",
    "created_at_utc": now,
    "updated_at_utc": now,
}

tmp_path = f"{path}.tmp.{os.getpid()}"
fd = os.open(tmp_path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
try:
    with os.fdopen(fd, "w") as f:
        json.dump(record, f, indent=2)
        f.write("\n")
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp_path, path)
except OSError as exc:
    try:
        if os.path.exists(tmp_path):
            os.unlink(tmp_path)
    except OSError:
        pass
    print(f"Failed to write environment manifest {path}: {exc}", file=sys.stderr)
    sys.exit(1)
' "$manifest_file" "$daemon_id" "$COMPOSE_PROJECT_NAME" "$KIQ_REPO_ROOT" "$KAFKA_RUNTIME" \
  "$env_name" "$KAFKA_SECURITY_MODE" "$ENVIRONMENT_FAULT_POLICY" "$SUBNET" \
  "$(kiq_project_network_name)" "$KIQ_EXPECTED_VOLUME_KEYS" "$pub_ports" "$expected_cluster_id"
}

# Update environment manifest with verified Cluster ID and initialized state
kiq_env_finalize_manifest() {
    local daemon_id="$1"
    local cluster_id="$2"
    local new_state="${3:-initialized}"
    local manifest_file
    manifest_file="$(kiq_env_manifest_file "$daemon_id" "$COMPOSE_PROJECT_NAME")"
    if [ ! -f "$manifest_file" ]; then
        return 0
    fi
    kiq_env_validate_manifest "$manifest_file" "$daemon_id" "$cluster_id" || return 1
    python3 -c '
import json, os, sys, time
path, cid, new_state = sys.argv[1:4]
with open(path) as f:
    d = json.load(f)
existing_cid = d.get("cluster_id")
if existing_cid and cid and existing_cid != cid:
    print(f"Cannot overwrite established Cluster ID {existing_cid} with {cid}", file=sys.stderr)
    sys.exit(1)
if cid:
    d["cluster_id"] = cid
d["state"] = new_state
d["updated_at_utc"] = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
tmp_path = f"{path}.tmp.{os.getpid()}"
fd = os.open(tmp_path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
with os.fdopen(fd, "w") as f:
    json.dump(d, f, indent=2)
    f.write("\n")
    f.flush()
    os.fsync(f.fileno())
os.replace(tmp_path, path)
' "$manifest_file" "$cluster_id" "$new_state"
}

# Pre-mutation purge check & post-purge removal of environment manifest
kiq_env_verify_manifest_for_purge() {
    local daemon_id="$1"
    local manifest_file
    manifest_file="$(kiq_env_manifest_file "$daemon_id" "$COMPOSE_PROJECT_NAME")"
    if [ ! -e "$manifest_file" ] && [ ! -L "$manifest_file" ]; then
        return 0
    fi
    kiq_env_validate_manifest "$manifest_file" "$daemon_id" ""
}

kiq_env_remove_manifest() {
    local daemon_id="$1"
    local manifest_file
    manifest_file="$(kiq_env_manifest_file "$daemon_id" "$COMPOSE_PROJECT_NAME")"
    if [ ! -e "$manifest_file" ] && [ ! -L "$manifest_file" ]; then
        return 0
    fi
    kiq_env_validate_manifest "$manifest_file" "$daemon_id" "" || return 1
    if ! rm -f "$manifest_file" 2>/dev/null || [ -e "$manifest_file" ]; then
        kiq_log_err "Failed to remove environment manifest '${manifest_file}'"
        return 1
    fi
    return 0
}
