#!/usr/bin/env bash
# ==============================================================================
# KIQ-PR02 Persistent KRaft Cluster Identity & Safe Storage Initialization
# (WP02.4)
#
# Safety guarantees:
#   - Generates one Kafka-compatible Cluster ID per authorized KRaft project via
#     native `kafka-storage random-uuid` (never hard-codes an example ID).
#   - Persists durable identity record scoped to (docker_daemon_id, project,
#     repo_root, runtime_mode="kraft") OUTSIDE the Git repository.
#   - Uses an atomic O_CREAT|O_EXCL initialization lock to prevent concurrent
#     first-time initialization races for the same project.
#   - Verifies stored `meta.properties` (`cluster.id` and `node.id`) across all
#     6 KRaft volumes BEFORE invoking `docker compose up`, preventing the
#     container entrypoint (`kafka-storage format --ignore-formatted`) from
#     silently creating replacement metadata on damaged/wiped volumes.
#   - Rejects wrong Cluster ID, wrong Node ID, legacy/foreign volumes, missing
#     metadata in previously initialized storage, and partial/ambiguous storage.
# ==============================================================================

if [ -n "${_KIQ_KRAFT_STORAGE_SH_LOADED:-}" ]; then
    return 0 2>/dev/null || exit 0
fi
_KIQ_KRAFT_STORAGE_SH_LOADED=1

# Node inventory for dedicated 6-node KRaft topology:
#   <service>:<node_id>:<role>:<volume_key>
KIQ_KRAFT_NODE_SPECS="
kafka-controller-1:101:controller:kraft-controller-1-metadata
kafka-controller-2:102:controller:kraft-controller-2-metadata
kafka-controller-3:103:controller:kraft-controller-3-metadata
kafka-1:1:broker:kraft-broker-1-data
kafka-2:2:broker:kraft-broker-2-data
kafka-3:3:broker:kraft-broker-3-data
"

_KIQ_KRAFT_INIT_LOCK_FILE=""

kiq_kraft_release_init_lock() {
    if [ -n "${_KIQ_KRAFT_INIT_LOCK_FILE:-}" ] && [ -f "$_KIQ_KRAFT_INIT_LOCK_FILE" ]; then
        rm -f "$_KIQ_KRAFT_INIT_LOCK_FILE" 2>/dev/null || true
    fi
    _KIQ_KRAFT_INIT_LOCK_FILE=""
}

# Acquire atomic exclusive initialization lock (O_CREAT|O_EXCL) for daemon+project (KU14)
kiq_kraft_acquire_init_lock() {
    local daemon_id="$1"
    local project="$2"
    local id_dir
    id_dir="$(kiq_kraft_identity_dir "$daemon_id")"
    mkdir -p "$id_dir"
    local lock_file="${id_dir}/${project}.init.lock"

    if ! python3 -c '
import json, os, sys, time
lock_path, proj, pid_str = sys.argv[1:4]
try:
    fd = os.open(lock_path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
except FileExistsError:
    owner = "unknown"
    try:
        with open(lock_path) as f:
            owner = f.read().strip()
    except Exception:
        pass
    print(f"Concurrent KRaft initialization lock already held ({lock_path}: {owner})", file=sys.stderr)
    sys.exit(1)
with os.fdopen(fd, "w") as f:
    json.dump({"project": proj, "pid": int(pid_str), "acquired_at_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())}, f)
    f.write("\n")
' "$lock_file" "$project" "$$"; then
        return 1
    fi
    _KIQ_KRAFT_INIT_LOCK_FILE="$lock_file"
    return 0
}

# Generate one Kafka-compatible 22-char base64url UUID via native kafka-storage random-uuid
kiq_kraft_generate_cluster_id() {
    local raw_id=""
    if [ -n "${KIQ_KRAFT_UUID_CMD:-}" ]; then
        raw_id="$(kiq_run_with_timeout "$COMMAND_TIMEOUT_SECONDS" "$KIQ_KRAFT_UUID_CMD" 2>/dev/null | head -n 1 | tr -d '\r\n[:space:]')" || return 1
    else
        raw_id="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" run --rm \
            --entrypoint kafka-storage \
            "confluentinc/cp-kafka:${KIQ_EFFECTIVE_KAFKA_VERSION}" \
            random-uuid 2>/dev/null | tail -n 1 | tr -d '\r\n[:space:]')" || return 1
    fi

    if [ -z "$raw_id" ] || [ "$raw_id" = "MkU3OEVBNTcwNTJENDM2Qk" ] || ! [[ "$raw_id" =~ ^[A-Za-z0-9_-]{22}$ ]]; then
        kiq_log_err "Generated KRaft Cluster ID is invalid: '${raw_id:-empty}'"
        return 1
    fi
    printf "%s\n" "$raw_id"
    return 0
}

# Inspect a single KRaft volume's /var/lib/kafka/data read-only.
# Emits one line:
#   ABSENT
#   EMPTY
#   FORMATTED|<cluster_id>|<node_id>|<version>
#   NON_EMPTY_UNFORMATTED
#   CORRUPT_META
kiq_kraft_inspect_volume_metadata() {
    local vol="$1"
    local vol_exists="$2"

    if [ "$vol_exists" != "true" ]; then
        printf "ABSENT\n"
        return 0
    fi

    local raw=""
    if [ -n "${KIQ_KRAFT_STORAGE_INSPECT_CMD:-}" ]; then
        if ! raw="$(kiq_run_with_timeout "$COMMAND_TIMEOUT_SECONDS" "$KIQ_KRAFT_STORAGE_INSPECT_CMD" "$vol" 2>/dev/null)"; then
            return 1
        fi
        printf "%s\n" "$raw" | head -n 1 | tr -d '\r'
        return 0
    fi

    # Read-only container inspection of mounted volume without modifying any byte
    if ! raw="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" run --rm \
        --entrypoint sh \
        -v "${vol}:/data:ro" \
        "confluentinc/cp-kafka:${KIQ_EFFECTIVE_KAFKA_VERSION}" \
        -c '
if [ -f /data/meta.properties ]; then
    cid="$(awk -F= "/^cluster\.id=/ {gsub(/\r/, \"\", \$2); print \$2; exit}" /data/meta.properties)"
    nid="$(awk -F= "/^node\.id=/ {gsub(/\r/, \"\", \$2); print \$2; exit}" /data/meta.properties)"
    ver="$(awk -F= "/^version=/ {gsub(/\r/, \"\", \$2); print \$2; exit}" /data/meta.properties)"
    if [ -n "$cid" ] && [ -n "$nid" ]; then
        printf "FORMATTED|%s|%s|%s\n" "$cid" "$nid" "${ver:-1}"
    else
        printf "CORRUPT_META\n"
    fi
else
    non_empty="$(ls -A /data 2>/dev/null | grep -vx "lost+found" | head -n 1 || true)"
    if [ -n "$non_empty" ]; then
        printf "NON_EMPTY_UNFORMATTED\n"
    else
        printf "EMPTY\n"
    fi
fi
' 2>/dev/null)"; then
        return 1
    fi
    printf "%s\n" "$raw" | tail -n 1 | tr -d '\r'
    return 0
}

# Persist or update the durable KRaft cluster identity record atomically (WP02.4)
kiq_kraft_write_identity_record() {
    local id_file="$1"
    local daemon_id="$2"
    local cluster_id="$3"
    local initialized_flag="$4"

    mkdir -p "$(dirname "$id_file")"
    python3 -c '
import json, os, sys, time
id_file, daemon_id, project, repo_root, cluster_id, kafka_ver, init_flag = sys.argv[1:8]
created_at = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
if os.path.exists(id_file):
    try:
        with open(id_file) as f:
            prev = json.load(f)
            if isinstance(prev, dict) and prev.get("created_at_utc"):
                created_at = prev["created_at_utc"]
    except Exception:
        pass
record = {
    "schema_version": 1,
    "runtime_mode": "kraft",
    "docker_daemon_id": daemon_id,
    "project": project,
    "repo_root": repo_root,
    "cluster_id": cluster_id,
    "kafka_version": kafka_ver,
    "initialized": init_flag == "true",
    "created_at_utc": created_at,
    "updated_at_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
    "nodes": {
        "kafka-controller-1": {"node_id": 101, "role": "controller", "volume": f"{project}_kraft-controller-1-metadata", "data_dir": "/var/lib/kafka/data"},
        "kafka-controller-2": {"node_id": 102, "role": "controller", "volume": f"{project}_kraft-controller-2-metadata", "data_dir": "/var/lib/kafka/data"},
        "kafka-controller-3": {"node_id": 103, "role": "controller", "volume": f"{project}_kraft-controller-3-metadata", "data_dir": "/var/lib/kafka/data"},
        "kafka-1": {"node_id": 1, "role": "broker", "volume": f"{project}_kraft-broker-1-data", "data_dir": "/var/lib/kafka/data"},
        "kafka-2": {"node_id": 2, "role": "broker", "volume": f"{project}_kraft-broker-2-data", "data_dir": "/var/lib/kafka/data"},
        "kafka-3": {"node_id": 3, "role": "broker", "volume": f"{project}_kraft-broker-3-data", "data_dir": "/var/lib/kafka/data"},
    },
}
tmp_path = f"{id_file}.tmp.{os.getpid()}"
with open(tmp_path, "w") as f:
    json.dump(record, f, indent=2)
    f.write("\n")
os.replace(tmp_path, id_file)
' "$id_file" "$daemon_id" "$COMPOSE_PROJECT_NAME" "$KIQ_REPO_ROOT" "$cluster_id" "$KIQ_EFFECTIVE_KAFKA_VERSION" "$initialized_flag"
}

# Remove the persistent KRaft identity record ONLY after verified purge completes
kiq_kraft_remove_identity_record() {
    local daemon_id=""
    if ! daemon_id="$(kiq_get_docker_daemon_id 2>/dev/null)"; then
        return 0
    fi
    local id_file
    id_file="$(kiq_kraft_identity_file "$daemon_id" "$COMPOSE_PROJECT_NAME")"
    if [ -f "$id_file" ]; then
        rm -f "$id_file" 2>/dev/null || true
    fi
    return 0
}

# Pre-start storage & persistent Cluster ID qualification (WP02.4):
# Exports KRAFT_CLUSTER_ID, KIQ_KRAFT_IDENTITY_FILE, and KIQ_KRAFT_FIRST_INIT (true|false).
# Fails closed BEFORE any `docker compose up` if any safety invariant is violated.
kiq_kraft_prepare_identity_and_storage() {
    if [ "${KAFKA_RUNTIME:-}" != "kraft" ]; then
        kiq_log_err "kiq_kraft_prepare_identity_and_storage called outside KAFKA_RUNTIME=kraft"
        return 1
    fi

    local daemon_id=""
    if ! daemon_id="$(kiq_get_docker_daemon_id)"; then
        kiq_log_err "Cannot initialize or verify KRaft identity: Docker daemon identity unavailable"
        return 1
    fi

    local id_file
    id_file="$(kiq_kraft_identity_file "$daemon_id" "$COMPOSE_PROJECT_NAME")"
    KIQ_KRAFT_IDENTITY_FILE="$id_file"
    KIQ_KRAFT_DAEMON_ID="$daemon_id"
    export KIQ_KRAFT_IDENTITY_FILE KIQ_KRAFT_DAEMON_ID

    # Enumerate existing volumes once (fail-closed)
    local all_vols=""
    if ! all_vols="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" volume ls --format '{{.Name}}' 2>/dev/null)"; then
        kiq_log_err "Failed to enumerate Docker volumes before KRaft storage verification"
        return 1
    fi

    # Reject any foreign legacy volumes for this project (WP02.4, WP02.9)
    local fkey fvol
    for fkey in $KIQ_FOREIGN_VOLUME_KEYS; do
        fvol="${COMPOSE_PROJECT_NAME}_${fkey}"
        if printf "%s\n" "$all_vols" | awk -v v="$fvol" '$0 == v {found=1; exit} END {exit found ? 0 : 1}'; then
            kiq_log_err "Refusing KRaft storage initialization: legacy/foreign volume '${fvol}' exists for project '${COMPOSE_PROJECT_NAME}'"
            return 1
        fi
    done

    # Inspect all 6 KRaft volumes read-only
    local formatted_count=0
    local empty_or_absent_count=0
    local observed_cluster_id=""
    local spec svc exp_nid role vkey vname v_exists v_state st_kind st_cid st_nid st_ver
    KIQ_KRAFT_STORAGE_SUMMARY=""

    for spec in $KIQ_KRAFT_NODE_SPECS; do
        IFS=':' read -r svc exp_nid role vkey <<< "$spec"
        vname="${COMPOSE_PROJECT_NAME}_${vkey}"
        v_exists=false
        if printf "%s\n" "$all_vols" | awk -v v="$vname" '$0 == v {found=1; exit} END {exit found ? 0 : 1}'; then
            v_exists=true
            # Existing volume must satisfy strict project/runtime ownership
            if ! kiq_is_owned_volume "$vname"; then
                kiq_log_err "Refusing KRaft startup: existing volume '${vname}' failed ownership/runtime label verification"
                return 1
            fi
        fi

        if ! v_state="$(kiq_kraft_inspect_volume_metadata "$vname" "$v_exists")"; then
            kiq_log_err "Failed to inspect KRaft storage metadata for volume '${vname}' (fail-closed)"
            return 1
        fi

        st_kind=""; st_cid=""; st_nid=""; st_ver=""
        IFS='|' read -r st_kind st_cid st_nid st_ver <<< "$v_state"

        case "$st_kind" in
            ABSENT|EMPTY)
                empty_or_absent_count=$((empty_or_absent_count + 1))
                KIQ_KRAFT_STORAGE_SUMMARY="${KIQ_KRAFT_STORAGE_SUMMARY}${svc}:${exp_nid}:${vname}:${st_kind}"$'\n'
                ;;
            FORMATTED)
                if [ "$st_nid" != "$exp_nid" ]; then
                    kiq_log_err "Stored node.id mismatch on '${vname}' (${svc}): expected node.id=${exp_nid}, found node.id=${st_nid}. Preserving storage; refusing startup."
                    return 1
                fi
                if [ -z "$observed_cluster_id" ]; then
                    observed_cluster_id="$st_cid"
                elif [ "$observed_cluster_id" != "$st_cid" ]; then
                    kiq_log_err "Cluster ID split across volumes: '${vname}' has cluster.id='${st_cid}' vs '${observed_cluster_id}'. Preserving storage; refusing startup."
                    return 1
                fi
                formatted_count=$((formatted_count + 1))
                KIQ_KRAFT_STORAGE_SUMMARY="${KIQ_KRAFT_STORAGE_SUMMARY}${svc}:${exp_nid}:${vname}:FORMATTED:${st_cid}"$'\n'
                ;;
            NON_EMPTY_UNFORMATTED)
                kiq_log_err "Ambiguous/damaged storage on '${vname}' (${svc}): directory is non-empty but lacks meta.properties. Preserving evidence; refusing automatic formatting."
                return 1
                ;;
            CORRUPT_META)
                kiq_log_err "Corrupt meta.properties on '${vname}' (${svc}): missing cluster.id or node.id. Preserving evidence; refusing automatic formatting."
                return 1
                ;;
            *)
                kiq_log_err "Unexpected storage inspection output for '${vname}': '${v_state}'"
                return 1
                ;;
        esac
    done

    # Evaluate identity record vs observed volume states (WP02.4 7-case contract)
    if [ -f "$id_file" ]; then
        local rec_info=""
        if ! rec_info="$(python3 -c '
import json, sys
path, exp_daemon, exp_proj, exp_root = sys.argv[1:5]
try:
    with open(path) as f:
        d = json.load(f)
except Exception as exc:
    print(f"ERR:invalid identity JSON: {exc}", file=sys.stderr)
    sys.exit(1)
rt_mode = d.get("runtime_mode")
if rt_mode != "kraft":
    print(f"ERR:identity record runtime_mode={rt_mode} != kraft", file=sys.stderr)
    sys.exit(1)
if d.get("docker_daemon_id") != exp_daemon:
    print("ERR:identity record daemon_id mismatch", file=sys.stderr)
    sys.exit(1)
if d.get("project") != exp_proj:
    print("ERR:identity record project mismatch", file=sys.stderr)
    sys.exit(1)
rec_root = d.get("repo_root")
if rec_root != exp_root:
    print(f"ERR:identity record repo_root mismatch ({rec_root} != {exp_root})", file=sys.stderr)
    sys.exit(1)
cid = d.get("cluster_id") or ""
if not cid:
    print("ERR:identity record missing cluster_id", file=sys.stderr)
    sys.exit(1)
init = "true" if d.get("initialized") is True else "false"
print(f"{cid}|{init}")
' "$id_file" "$daemon_id" "$COMPOSE_PROJECT_NAME" "$KIQ_REPO_ROOT")"; then
            kiq_log_err "KRaft identity record verification failed (${id_file})"
            return 1
        fi

        local rec_cid="" rec_init=""
        IFS='|' read -r rec_cid rec_init <<< "$rec_info"

        # Reject conflicting caller-supplied KRAFT_CLUSTER_ID
        if [ -n "${KRAFT_CLUSTER_ID:-}" ] && [ "$KRAFT_CLUSTER_ID" != "$rec_cid" ]; then
            kiq_log_err "Requested KRAFT_CLUSTER_ID='${KRAFT_CLUSTER_ID}' conflicts with persisted project Cluster ID '${rec_cid}'"
            return 1
        fi

        if [ "$rec_init" != "true" ]; then
            kiq_log_err "Interrupted or partial first initialization detected for project '${COMPOSE_PROJECT_NAME}' (identity=${id_file}, initialized=false, formatted_volumes=${formatted_count}/6)."
            kiq_log_err "Preserving evidence. Inspect volumes or purge disposable project explicitly before retrying."
            return 1
        fi

        # Previously initialized project MUST have all 6 formatted volumes matching rec_cid
        if [ "$formatted_count" -ne 6 ] || [ "$empty_or_absent_count" -ne 0 ]; then
            kiq_log_err "Missing metadata in previously initialized KRaft project '${COMPOSE_PROJECT_NAME}' (formatted=${formatted_count}/6, empty/absent=${empty_or_absent_count}/6)."
            kiq_log_err "Refusing to start because container auto-format would fabricate replacement metadata. Manual recovery required."
            return 1
        fi

        if [ "$observed_cluster_id" != "$rec_cid" ]; then
            kiq_log_err "Stored Cluster ID mismatch: volumes contain '${observed_cluster_id}' but persisted identity expects '${rec_cid}'. Refusing startup."
            return 1
        fi

        KRAFT_CLUSTER_ID="$rec_cid"
        KIQ_KRAFT_FIRST_INIT="false"
        export KRAFT_CLUSTER_ID KIQ_KRAFT_FIRST_INIT
        return 0
    fi

    # No identity record exists yet:
    # Any pre-formatted volume without a matching identity record is ambiguous -> fail closed!
    if [ "$formatted_count" -gt 0 ]; then
        kiq_log_err "Ambiguous KRaft storage: found ${formatted_count}/6 formatted volume(s) (cluster.id='${observed_cluster_id}') with no persisted identity record (${id_file})."
        kiq_log_err "Preserving storage; refusing to adopt or reformat untracked metadata."
        return 1
    fi

    # Brand-new authorized project with 6 absent/empty volumes: acquire exclusive lock and initialize once
    if ! kiq_kraft_acquire_init_lock "$daemon_id" "$COMPOSE_PROJECT_NAME"; then
        return 1
    fi

    # Re-check record inside exclusive lock against race condition
    if [ -f "$id_file" ]; then
        kiq_kraft_release_init_lock
        kiq_log_err "Concurrent initialization completed while waiting for lock (${id_file}); re-run safely."
        return 1
    fi

    local new_cid="${KRAFT_CLUSTER_ID:-}"
    if [ -z "$new_cid" ]; then
        if ! new_cid="$(kiq_kraft_generate_cluster_id)"; then
            kiq_kraft_release_init_lock
            return 1
        fi
    fi

    if ! kiq_kraft_write_identity_record "$id_file" "$daemon_id" "$new_cid" "false"; then
        kiq_kraft_release_init_lock
        kiq_log_err "Failed to persist initial KRaft identity record (${id_file})"
        return 1
    fi

    KRAFT_CLUSTER_ID="$new_cid"
    KIQ_KRAFT_FIRST_INIT="true"
    export KRAFT_CLUSTER_ID KIQ_KRAFT_FIRST_INIT
    return 0
}

# Mark project identity initialized=true ONLY after all 6 nodes have formatted and matched
# expected cluster.id and node.id (WP02.4)
kiq_kraft_confirm_initialized() {
    if [ "${KIQ_KRAFT_FIRST_INIT:-false}" != "true" ]; then
        return 0
    fi

    local all_vols=""
    if ! all_vols="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" volume ls --format '{{.Name}}' 2>/dev/null)"; then
        kiq_kraft_release_init_lock
        kiq_log_err "Failed to list Docker volumes while confirming KRaft initialization"
        return 1
    fi

    local spec svc exp_nid role vkey vname v_exists v_state st_kind st_cid st_nid st_ver
    for spec in $KIQ_KRAFT_NODE_SPECS; do
        IFS=':' read -r svc exp_nid role vkey <<< "$spec"
        vname="${COMPOSE_PROJECT_NAME}_${vkey}"
        v_exists=false
        if printf "%s\n" "$all_vols" | awk -v v="$vname" '$0 == v {found=1; exit} END {exit found ? 0 : 1}'; then
            v_exists=true
        fi
        if ! v_state="$(kiq_kraft_inspect_volume_metadata "$vname" "$v_exists")"; then
            kiq_kraft_release_init_lock
            kiq_log_err "Failed to verify meta.properties on '${vname}' after first boot"
            return 1
        fi
        st_kind=""; st_cid=""; st_nid=""; st_ver=""
        IFS='|' read -r st_kind st_cid st_nid st_ver <<< "$v_state"
        if [ "$st_kind" != "FORMATTED" ] || [ "$st_cid" != "$KRAFT_CLUSTER_ID" ] || [ "$st_nid" != "$exp_nid" ]; then
            kiq_kraft_release_init_lock
            kiq_log_err "Post-init metadata verification failed for '${vname}' (${svc}): expected FORMATTED|${KRAFT_CLUSTER_ID}|${exp_nid}, got '${v_state}'"
            return 1
        fi
    done

    kiq_kraft_write_identity_record "$KIQ_KRAFT_IDENTITY_FILE" "$KIQ_KRAFT_DAEMON_ID" "$KRAFT_CLUSTER_ID" "true"
    kiq_kraft_release_init_lock
    KIQ_KRAFT_FIRST_INIT="false"
    export KIQ_KRAFT_FIRST_INIT
    return 0
}
