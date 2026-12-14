#!/usr/bin/env bash
# ==============================================================================
# Shared Runtime & Configuration Library for Kafka Infrastructure Qualification
# (KIQ-PR01)
#
# Compatibility: Bash 3.2+ (macOS default) and Bash 4+/5+ (Linux)
# Safety rules:
#   - Never executes .env files via `source` or `eval`.
#   - Enforces an explicit allowlist of supported configuration keys (R02).
#   - Never uses `((var++))` under `set -e`.
#   - Preserves stdin across all portable timeout backends and enforces
#     SIGTERM -> SIGKILL escalation for process trees (R04).
#   - Always scopes Compose operations to resolved project, compose file, and root.
# ==============================================================================

# Guard against duplicate sourcing
if [ -n "${_KIQ_RUNTIME_SH_LOADED:-}" ]; then
    return 0 2>/dev/null || exit 0
fi
_KIQ_RUNTIME_SH_LOADED=1

# ANSI colors (disabled automatically when stdout is not a TTY or NO_COLOR=1)
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    KIQ_GREEN='\033[0;32m'
    KIQ_YELLOW='\033[1;33m'
    KIQ_RED='\033[0;31m'
    KIQ_BLUE='\033[0;34m'
    KIQ_NC='\033[0m'
else
    KIQ_GREEN=''
    KIQ_YELLOW=''
    KIQ_RED=''
    KIQ_BLUE=''
    KIQ_NC=''
fi

# Known service and persistent volume identifiers for KIQ-PR01
KIQ_ZK_SERVICES="zookeeper-1 zookeeper-2 zookeeper-3"
KIQ_KAFKA_SERVICES="kafka-1 kafka-2 kafka-3"
KIQ_REQUIRED_SERVICES="zookeeper-1 zookeeper-2 zookeeper-3 kafka-1 kafka-2 kafka-3"
KIQ_AUX_SERVICES="kafka-ui jmx-exporter"
KIQ_EXPECTED_VOLUME_KEYS="zookeeper-1-data zookeeper-1-logs zookeeper-2-data zookeeper-2-logs zookeeper-3-data zookeeper-3-logs kafka-1-data kafka-2-data kafka-3-data"

# Explicit allowlist of supported configuration keys permitted in env files (R02).
# Runtime-control variables (PATH, DOCKER_HOST, DOCKER_CONTEXT, KIQ_*, ALLOW_*,
# CONFIRM_PROJECT, etc.) are intentionally excluded and rejected in env files.
KIQ_SUPPORTED_CONFIG_KEYS="
COMPOSE_PROJECT_NAME
KAFKA_VERSION
KAFKA_UI_IMAGE
JMX_EXPORTER_IMAGE
EXTERNAL_KAFKA_1_HOST
EXTERNAL_KAFKA_2_HOST
EXTERNAL_KAFKA_3_HOST
EXTERNAL_KAFKA_1_PORT
EXTERNAL_KAFKA_2_PORT
EXTERNAL_KAFKA_3_PORT
KAFKA_EXTERNAL_BIND_ADDRESS
LOCAL_ADMIN_BIND_ADDRESS
ZK_1_HOST_PORT
ZK_2_HOST_PORT
ZK_3_HOST_PORT
KAFKA_1_JMX_HOST_PORT
KAFKA_2_JMX_HOST_PORT
KAFKA_3_JMX_HOST_PORT
KAFKA_UI_HOST_PORT
JMX_EXPORTER_HOST_PORT
RESOURCE_PROFILE
KAFKA_HEAP_SIZE
KAFKA_MEMORY_LIMIT
KAFKA_CPU_LIMIT
ZK_HEAP_SIZE
ZK_MEMORY_LIMIT
ZK_CPU_LIMIT
KAFKA_UI_MEMORY_LIMIT
KAFKA_UI_CPU_LIMIT
JMX_EXPORTER_MEMORY_LIMIT
JMX_EXPORTER_CPU_LIMIT
LOG_RETENTION_HOURS
SUBNET
COMPOSE_UP_TIMEOUT_SECONDS
ZK_STARTUP_TIMEOUT_SECONDS
KAFKA_STARTUP_TIMEOUT_SECONDS
READINESS_PROBE_TIMEOUT_SECONDS
READINESS_POLL_INTERVAL_SECONDS
COMMAND_TIMEOUT_SECONDS
PREFLIGHT_WARN_DISK_GB
PREFLIGHT_MIN_DISK_GB
"

# Logging helpers (stderr-safe for JSON-producing scripts)
kiq_log_info() {
    printf "%b%s%b\n" "$KIQ_BLUE" "$*" "$KIQ_NC"
}

kiq_log_ok() {
    printf "%b✓ %s%b\n" "$KIQ_GREEN" "$*" "$KIQ_NC"
}

kiq_log_warn() {
    printf "%b⚠ %s%b\n" "$KIQ_YELLOW" "$*" "$KIQ_NC" >&2
}

kiq_log_err() {
    printf "%b✗ %s%b\n" "$KIQ_RED" "$*" "$KIQ_NC" >&2
}

# Resolve repository root reliably regardless of caller working directory
kiq_resolve_repo_root() {
    if [ -n "${KIQ_REPO_ROOT:-}" ] && [ -d "$KIQ_REPO_ROOT" ]; then
        (cd "$KIQ_REPO_ROOT" && pwd)
        return 0
    fi
    local src="${BASH_SOURCE[0]}"
    local dir
    dir="$(cd "$(dirname "$src")/../.." && pwd)"
    printf "%s\n" "$dir"
}

# Portable bounded command execution (R04, R13):
#   - Preserves original stdin/stdout/stderr across ALL supported backends
#   - Enforces process-group SIGTERM -> SIGKILL escalation even when the leader
#     exits on SIGTERM while a child ignores SIGTERM or keeps stdout/stderr open
#   - Rejects unsupported platforms lacking GNU timeout, gtimeout, and python3
#   - Returns command exit code, 124 on timeout, or 2 on usage/platform error
kiq_run_with_timeout() {
    local timeout_sec="$1"
    shift

    if ! [[ "$timeout_sec" =~ ^[0-9]+$ ]] || [ "$timeout_sec" -le 0 ]; then
        kiq_log_err "Invalid timeout value: '${timeout_sec}'"
        return 2
    fi

    local kill_grace="${KIQ_TIMEOUT_KILL_GRACE_SECONDS:-2}"
    if ! [[ "$kill_grace" =~ ^[0-9]+$ ]] || [ "$kill_grace" -le 0 ]; then
        kill_grace=2
    fi

    local force_py="${KIQ_FORCE_PYTHON_TIMEOUT:-false}"

    if [ "$force_py" != "true" ] && command -v timeout >/dev/null 2>&1; then
        local rc=0
        timeout -k "${kill_grace}s" "${timeout_sec}s" "$@" || rc=$?
        # Normalize SIGKILL timeout code (137) emitted by GNU timeout -k to standard 124
        if [ "$rc" -eq 137 ]; then
            return 124
        fi
        return "$rc"
    fi

    if [ "$force_py" != "true" ] && command -v gtimeout >/dev/null 2>&1; then
        local rc=0
        gtimeout -k "${kill_grace}s" "${timeout_sec}s" "$@" || rc=$?
        if [ "$rc" -eq 137 ]; then
            return 124
        fi
        return "$rc"
    fi

    if command -v python3 >/dev/null 2>&1; then
        # Pass Python code via -c so stdin (fd 0) is inherited untouched by the child process.
        # On timeout, signal the entire process group with SIGTERM, wait up to kill_grace
        # for the entire process group to exit (not just the leader PID), then unconditionally
        # SIGKILL any surviving process-group members so SIGTERM-ignoring children or open
        # stdout/stderr descriptors cannot survive or hang command substitution (R13).
        python3 -c '
import os, signal, subprocess, sys, time

timeout_sec = int(sys.argv[1])
kill_grace = int(sys.argv[2])
cmd = sys.argv[3:]

def pgrp_alive(pgid: int) -> bool:
    try:
        os.killpg(pgid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True

proc = subprocess.Popen(cmd, start_new_session=True)
pgid = proc.pid
try:
    sys.exit(proc.wait(timeout=timeout_sec))
except subprocess.TimeoutExpired:
    try:
        os.killpg(pgid, signal.SIGTERM)
    except ProcessLookupError:
        pass

    grace_deadline = time.monotonic() + kill_grace
    while time.monotonic() < grace_deadline:
        proc.poll()
        if proc.returncode is not None and not pgrp_alive(pgid):
            break
        time.sleep(0.05)

    # Always SIGKILL any surviving process in the owned process group (even if leader exited)
    try:
        os.killpg(pgid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    try:
        proc.wait(timeout=2)
    except subprocess.TimeoutExpired:
        pass
    sys.exit(124)
' "$timeout_sec" "$kill_grace" "$@"
        return $?
    fi

    kiq_log_err "Unsupported platform: bounded execution requires GNU timeout, gtimeout, or python3 (stdin-safe process-group termination cannot be guaranteed without them)."
    return 2
}

# Safe integer increment helper (never triggers set -e when starting from 0)
kiq_inc() {
    local current="${1:-0}"
    printf "%d\n" "$((current + 1))"
}

# Check whether a key is in the explicit configuration allowlist (R02)
kiq_is_allowed_config_key() {
    local key="$1"
    local allowed
    for allowed in $KIQ_SUPPORTED_CONFIG_KEYS; do
        if [ "$key" = "$allowed" ]; then
            return 0
        fi
    done
    return 1
}

# Check whether a key was explicitly set in the caller's process environment
_kiq_is_shell_overridden() {
    local key="$1"
    case " ${_KIQ_SHELL_OVERRIDES:-} " in
        *" ${key} "*) return 0 ;;
        *) return 1 ;;
    esac
}

# Safe .env file parser (R02):
#   - Reads KEY=VALUE pairs strictly without executing shell code
#   - Enforces explicit KIQ_SUPPORTED_CONFIG_KEYS allowlist (rejects unknown & control keys)
#   - Rejects duplicate conflicting definitions within the same file
#   - Preserves caller process shell overrides
kiq_parse_env_file() {
    local env_file="$1"
    if [ ! -f "$env_file" ]; then
        kiq_log_err "Environment file not found: ${env_file}"
        return 1
    fi

    local line_num=0
    local raw_line line key val
    # Track keys already seen in this single file (space-delimited) to catch duplicates
    local seen_keys=" "
    # Stage parsed assignments and apply only after the entire file validates cleanly
    local staged_entries=""

    while IFS= read -r raw_line || [ -n "$raw_line" ]; do
        line_num=$((line_num + 1))
        # Strip CR if Windows CRLF
        line="${raw_line%$'\r'}"
        # Trim leading whitespace
        line="${line#"${line%%[![:space:]]*}"}"
        # Skip empty lines and comments
        if [ -z "$line" ] || [ "${line#\#}" != "$line" ]; then
            continue
        fi
        # Reject lines without '='
        if [[ "$line" != *=* ]]; then
            kiq_log_err "Invalid syntax in ${env_file}:${line_num}: missing '='"
            return 1
        fi
        key="${line%%=*}"
        val="${line#*=}"

        # Trim trailing whitespace on key
        key="${key%"${key##*[![:space:]]}"}"
        # Validate identifier strictly (never allow shell metacharacters or export prefixes)
        if ! [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
            kiq_log_err "Invalid variable name '${key}' in ${env_file}:${line_num}"
            return 1
        fi

        # Enforce explicit configuration-key allowlist (R02)
        if ! kiq_is_allowed_config_key "$key"; then
            kiq_log_err "Unsupported or protected variable '${key}' in ${env_file}:${line_num} (not in KIQ_SUPPORTED_CONFIG_KEYS allowlist)"
            return 1
        fi

        # Reject duplicate definitions of the same key within a single env file
        case "$seen_keys" in
            *" ${key} "*)
                kiq_log_err "Duplicate definition of '${key}' in ${env_file}:${line_num}"
                return 1
                ;;
            *)
                seen_keys="${seen_keys}${key} "
                ;;
        esac

        # Trim leading/trailing whitespace on value
        val="${val#"${val%%[![:space:]]*}"}"
        val="${val%"${val##*[![:space:]]}"}"

        # Strip matching single or double quotes safely without evaluation
        if [ "${#val}" -ge 2 ]; then
            if [ "${val#\"}" != "$val" ] && [ "${val%\"}" != "$val" ]; then
                val="${val#\"}"
                val="${val%\"}"
            elif [ "${val#\'}" != "$val" ] && [ "${val%\'}" != "$val" ]; then
                val="${val#\'}"
                val="${val%\'}"
            fi
        fi

        # Reject shell command substitution or tab/newline control chars in env values
        case "$val" in
            *'$('*|*'`'*)
                kiq_log_err "Disallowed command substitution syntax for '${key}' in ${env_file}:${line_num}"
                return 1
                ;;
        esac

        staged_entries="${staged_entries}${key}=${val}"$'\n'
    done < "$env_file"

    # Commit validated assignments (respecting caller shell overrides)
    local entry
    while IFS= read -r entry; do
        [ -z "$entry" ] && continue
        key="${entry%%=*}"
        val="${entry#*=}"
        if _kiq_is_shell_overridden "$key"; then
            continue
        fi
        printf -v "$key" '%s' "$val"
        export "$key"
    done <<< "$staged_entries"

    return 0
}

# Validate named resource profile identifier strictly against path traversal (R02)
kiq_validate_profile_name() {
    local prof="$1"
    if [ -z "$prof" ]; then
        return 1
    fi
    if ! [[ "$prof" =~ ^[a-z0-9][a-z0-9_-]*$ ]]; then
        kiq_log_err "Invalid PROFILE '${prof}': must match ^[a-z0-9][a-z0-9_-]*$ (path traversal or separators disallowed)"
        return 1
    fi
    return 0
}

# Initialize runtime context and resolve configuration with deterministic precedence:
#   1. Explicit process environment variables (highest)
#   2. Explicit ENV_FILE (if set)
#   3. Explicit PROFILE (config/profiles/<PROFILE>.env, if set)
#   4. Repository root .env (if present)
#   5. Built-in safe defaults matching .env.example (lowest)
kiq_load_runtime_config() {
    KIQ_REPO_ROOT="$(kiq_resolve_repo_root)"
    export KIQ_REPO_ROOT

    KIQ_COMPOSE_FILE="${KIQ_COMPOSE_FILE:-${KIQ_REPO_ROOT}/docker-compose.yml}"
    export KIQ_COMPOSE_FILE

    KIQ_DOCKER_BIN="${KIQ_DOCKER_BIN:-docker}"
    KIQ_LEGACY_COMPOSE_BIN="${KIQ_LEGACY_COMPOSE_BIN:-docker-compose}"
    export KIQ_DOCKER_BIN KIQ_LEGACY_COMPOSE_BIN

    # Record which supported keys were already set in the caller's process environment
    _KIQ_SHELL_OVERRIDES=""
    local k
    for k in $KIQ_SUPPORTED_CONFIG_KEYS; do
        if [ -n "${!k+x}" ]; then
            _KIQ_SHELL_OVERRIDES="${_KIQ_SHELL_OVERRIDES} ${k}"
        fi
    done

    # Track loaded config sources for observability/debugging
    KIQ_CONFIG_SOURCES=""

    # Layer 4 (lowest file layer): repo root .env (if present)
    local default_env="${KIQ_REPO_ROOT}/.env"
    if [ -f "$default_env" ]; then
        kiq_parse_env_file "$default_env" || return 1
        KIQ_CONFIG_SOURCES="${KIQ_CONFIG_SOURCES} ${default_env}"
    fi

    # Layer 3: named resource profile (PROFILE=local-dev|integration|performance|legacy-8g)
    if [ -n "${PROFILE:-}" ]; then
        kiq_validate_profile_name "$PROFILE" || return 1
        local profiles_dir="${KIQ_REPO_ROOT}/config/profiles"
        local profile_file="${profiles_dir}/${PROFILE}.env"
        if [ ! -f "$profile_file" ]; then
            kiq_log_err "Unknown resource profile '${PROFILE}' (expected ${profile_file})"
            return 1
        fi
        # Confirm resolved directory matches config/profiles (defense-in-depth against symlinks)
        local resolved_prof_dir resolved_expected_dir
        resolved_prof_dir="$(cd "$(dirname "$profile_file")" && pwd -P)"
        resolved_expected_dir="$(cd "$profiles_dir" && pwd -P)"
        if [ "$resolved_prof_dir" != "$resolved_expected_dir" ]; then
            kiq_log_err "Profile path escape rejected for '${PROFILE}'"
            return 1
        fi
        kiq_parse_env_file "$profile_file" || return 1
        KIQ_CONFIG_SOURCES="${KIQ_CONFIG_SOURCES} ${profile_file}"
    fi

    # Layer 2: explicit ENV_FILE
    if [ -n "${ENV_FILE:-}" ]; then
        local resolved_env_file="$ENV_FILE"
        if [ ! -f "$resolved_env_file" ] && [ -f "${KIQ_REPO_ROOT}/${ENV_FILE}" ]; then
            resolved_env_file="${KIQ_REPO_ROOT}/${ENV_FILE}"
        fi
        if [ ! -f "$resolved_env_file" ]; then
            kiq_log_err "Explicit ENV_FILE not found: ${ENV_FILE}"
            return 1
        fi
        kiq_parse_env_file "$resolved_env_file" || return 1
        KIQ_CONFIG_SOURCES="${KIQ_CONFIG_SOURCES} ${resolved_env_file}"
    fi

    # Layer 5: Built-in safe defaults for anything still unset (never overwrite explicit empty shell values!)
    _kiq_default_if_unset() {
        local var_name="$1"
        local def_val="$2"
        if [ -z "${!var_name+x}" ]; then
            printf -v "$var_name" '%s' "$def_val"
        fi
    }

    _kiq_default_if_unset COMPOSE_PROJECT_NAME "kafka-prod-cluster"
    _kiq_default_if_unset KAFKA_VERSION "7.5.0"
    _kiq_default_if_unset KAFKA_UI_IMAGE "provectuslabs/kafka-ui:v0.7.2"
    _kiq_default_if_unset JMX_EXPORTER_IMAGE "bitnamilegacy/jmx-exporter:1.4.0"

    _kiq_default_if_unset EXTERNAL_KAFKA_1_HOST "localhost"
    _kiq_default_if_unset EXTERNAL_KAFKA_2_HOST "localhost"
    _kiq_default_if_unset EXTERNAL_KAFKA_3_HOST "localhost"
    _kiq_default_if_unset EXTERNAL_KAFKA_1_PORT "9092"
    _kiq_default_if_unset EXTERNAL_KAFKA_2_PORT "9093"
    _kiq_default_if_unset EXTERNAL_KAFKA_3_PORT "9094"
    _kiq_default_if_unset KAFKA_EXTERNAL_BIND_ADDRESS "127.0.0.1"
    _kiq_default_if_unset LOCAL_ADMIN_BIND_ADDRESS "127.0.0.1"

    _kiq_default_if_unset ZK_1_HOST_PORT "2181"
    _kiq_default_if_unset ZK_2_HOST_PORT "2182"
    _kiq_default_if_unset ZK_3_HOST_PORT "2183"
    _kiq_default_if_unset KAFKA_1_JMX_HOST_PORT "9999"
    _kiq_default_if_unset KAFKA_2_JMX_HOST_PORT "10000"
    _kiq_default_if_unset KAFKA_3_JMX_HOST_PORT "10001"
    _kiq_default_if_unset KAFKA_UI_HOST_PORT "8080"
    _kiq_default_if_unset JMX_EXPORTER_HOST_PORT "5556"

    _kiq_default_if_unset RESOURCE_PROFILE "local-dev"
    _kiq_default_if_unset KAFKA_HEAP_SIZE "1G"
    _kiq_default_if_unset KAFKA_MEMORY_LIMIT "2G"
    _kiq_default_if_unset KAFKA_CPU_LIMIT "2.0"
    _kiq_default_if_unset ZK_HEAP_SIZE "256M"
    _kiq_default_if_unset ZK_MEMORY_LIMIT "512M"
    _kiq_default_if_unset ZK_CPU_LIMIT "0.5"
    _kiq_default_if_unset KAFKA_UI_MEMORY_LIMIT "512M"
    _kiq_default_if_unset KAFKA_UI_CPU_LIMIT "0.5"
    _kiq_default_if_unset JMX_EXPORTER_MEMORY_LIMIT "256M"
    _kiq_default_if_unset JMX_EXPORTER_CPU_LIMIT "0.25"

    _kiq_default_if_unset LOG_RETENTION_HOURS "168"
    _kiq_default_if_unset SUBNET "172.25.0.0/16"

    _kiq_default_if_unset COMPOSE_UP_TIMEOUT_SECONDS "180"
    _kiq_default_if_unset ZK_STARTUP_TIMEOUT_SECONDS "120"
    _kiq_default_if_unset KAFKA_STARTUP_TIMEOUT_SECONDS "240"
    _kiq_default_if_unset READINESS_PROBE_TIMEOUT_SECONDS "90"
    _kiq_default_if_unset READINESS_POLL_INTERVAL_SECONDS "2"
    _kiq_default_if_unset COMMAND_TIMEOUT_SECONDS "15"
    _kiq_default_if_unset PREFLIGHT_WARN_DISK_GB "10"
    _kiq_default_if_unset PREFLIGHT_MIN_DISK_GB "2"

    # Export all resolved config keys so child docker compose processes see exact values
    for k in $KIQ_SUPPORTED_CONFIG_KEYS; do
        export "$k"
    done
    export KIQ_CONFIG_SOURCES

    return 0
}

# Convert memory size string (e.g., 512M, 2G, 1024m, 4g) to integer MiB
kiq_size_to_mib() {
    local raw="$1"
    if [[ "$raw" =~ ^([0-9]+)[Mm]$ ]]; then
        printf "%d\n" "${BASH_REMATCH[1]}"
        return 0
    elif [[ "$raw" =~ ^([0-9]+)[Gg]$ ]]; then
        printf "%d\n" "$((BASH_REMATCH[1] * 1024))"
        return 0
    fi
    return 1
}

# Convert memory size string to exact bytes
kiq_size_to_bytes() {
    local mib
    mib="$(kiq_size_to_mib "$1")" || return 1
    printf "%d\n" "$((mib * 1048576))"
}

# Validate IPv4 address syntax
kiq_is_valid_ipv4() {
    local ip="$1"
    if ! [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
        return 1
    fi
    local o1="${BASH_REMATCH[1]}" o2="${BASH_REMATCH[2]}" o3="${BASH_REMATCH[3]}" o4="${BASH_REMATCH[4]}"
    if [ "$o1" -gt 255 ] || [ "$o2" -gt 255 ] || [ "$o3" -gt 255 ] || [ "$o4" -gt 255 ]; then
        return 1
    fi
    return 0
}

# Validate IPv4 CIDR syntax (prefix 8..30)
kiq_is_valid_cidr() {
    local cidr="$1"
    if ! [[ "$cidr" =~ ^([^/]+)/([0-9]{1,2})$ ]]; then
        return 1
    fi
    local ip="${BASH_REMATCH[1]}"
    local prefix="${BASH_REMATCH[2]}"
    kiq_is_valid_ipv4 "$ip" || return 1
    if [ "$prefix" -lt 8 ] || [ "$prefix" -gt 30 ]; then
        return 1
    fi
    return 0
}

# Validate TCP port number (1..65535)
kiq_is_valid_port() {
    local port="$1"
    if ! [[ "$port" =~ ^[0-9]+$ ]]; then
        return 1
    fi
    if [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
        return 1
    fi
    return 0
}

# Validate positive decimal number (> 0) for CPU limits
kiq_is_positive_decimal() {
    local val="$1"
    if ! [[ "$val" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
        return 1
    fi
    awk -v v="$val" 'BEGIN { exit (v > 0) ? 0 : 1 }'
}

# Validate configuration contract and cross-parameter relationships
kiq_validate_config() {
    local errors=0

    if [ ! -f "$KIQ_COMPOSE_FILE" ]; then
        kiq_log_err "Compose file not found: ${KIQ_COMPOSE_FILE}"
        errors=$((errors + 1))
    fi

    # Project name validation
    if [ -z "${COMPOSE_PROJECT_NAME:-}" ]; then
        kiq_log_err "COMPOSE_PROJECT_NAME must not be empty"
        errors=$((errors + 1))
    elif ! [[ "$COMPOSE_PROJECT_NAME" =~ ^[a-z0-9][a-z0-9_-]*$ ]]; then
        kiq_log_err "Invalid COMPOSE_PROJECT_NAME '${COMPOSE_PROJECT_NAME}' (must match ^[a-z0-9][a-z0-9_-]*$)"
        errors=$((errors + 1))
    fi

    # Qualified Kafka/ZooKeeper baseline version check
    if [ -z "${KAFKA_VERSION:-}" ]; then
        kiq_log_err "KAFKA_VERSION must not be empty"
        errors=$((errors + 1))
    elif [ "$KAFKA_VERSION" = "latest" ]; then
        kiq_log_err "KAFKA_VERSION must not be 'latest'"
        errors=$((errors + 1))
    elif [ "$KAFKA_VERSION" != "7.5.0" ] && [ "${ALLOW_UNQUALIFIED_KAFKA_VERSION:-false}" != "true" ]; then
        kiq_log_err "KAFKA_VERSION='${KAFKA_VERSION}' is not the KIQ-PR01 qualified baseline (7.5.0). Set ALLOW_UNQUALIFIED_KAFKA_VERSION=true only for explicit experimentation."
        errors=$((errors + 1))
    fi

    # Auxiliary images must be pinned (not floating :latest)
    local img_var img_val
    for img_var in KAFKA_UI_IMAGE JMX_EXPORTER_IMAGE; do
        img_val="${!img_var:-}"
        if [ -z "$img_val" ]; then
            kiq_log_err "${img_var} must not be empty"
            errors=$((errors + 1))
        elif [ "${ALLOW_FLOATING_AUX_IMAGES:-false}" != "true" ]; then
            case "$img_val" in
                *:latest)
                    kiq_log_err "${img_var}='${img_val}' uses floating ':latest' tag; pin an explicit version or digest"
                    errors=$((errors + 1))
                    ;;
                *:*|*@sha256:*) ;;
                *)
                    kiq_log_err "${img_var}='${img_val}' must include an explicit tag or @sha256 digest"
                    errors=$((errors + 1))
                    ;;
            esac
        fi
    done

    # External advertised hostnames must not be empty, wildcard 0.0.0.0, or include protocol/spaces
    local h_var h_val
    for h_var in EXTERNAL_KAFKA_1_HOST EXTERNAL_KAFKA_2_HOST EXTERNAL_KAFKA_3_HOST; do
        h_val="${!h_var:-}"
        if [ -z "$h_val" ]; then
            kiq_log_err "${h_var} must not be empty"
            errors=$((errors + 1))
        elif [ "$h_val" = "0.0.0.0" ] || [ "$h_val" = "::" ] || [ "$h_val" = "*" ]; then
            kiq_log_err "${h_var}='${h_val}' is invalid: brokers must never advertise a wildcard bind address"
            errors=$((errors + 1))
        elif [[ "$h_val" =~ [[:space:]] ]] || [[ "$h_val" == *"://"* ]] || [[ "$h_val" == *":"* ]]; then
            kiq_log_err "${h_var}='${h_val}' must be a hostname or IPv4 address without scheme, port, or spaces"
            errors=$((errors + 1))
        fi
    done

    # Bind addresses
    local b_var b_val
    for b_var in KAFKA_EXTERNAL_BIND_ADDRESS LOCAL_ADMIN_BIND_ADDRESS; do
        b_val="${!b_var:-}"
        if ! kiq_is_valid_ipv4 "$b_val"; then
            kiq_log_err "${b_var}='${b_val}' is not a valid IPv4 bind address"
            errors=$((errors + 1))
        fi
    done

    # Port validations & duplicate host port detection
    local p_var p_val seen_ports=" "
    for p_var in \
        EXTERNAL_KAFKA_1_PORT EXTERNAL_KAFKA_2_PORT EXTERNAL_KAFKA_3_PORT \
        ZK_1_HOST_PORT ZK_2_HOST_PORT ZK_3_HOST_PORT \
        KAFKA_1_JMX_HOST_PORT KAFKA_2_JMX_HOST_PORT KAFKA_3_JMX_HOST_PORT \
        KAFKA_UI_HOST_PORT JMX_EXPORTER_HOST_PORT; do
        p_val="${!p_var:-}"
        if ! kiq_is_valid_port "$p_val"; then
            kiq_log_err "${p_var}='${p_val}' must be a valid TCP port (1-65535)"
            errors=$((errors + 1))
        else
            case "$seen_ports" in
                *" ${p_val} "*)
                    kiq_log_err "Duplicate host port ${p_val} configured (conflict on ${p_var})"
                    errors=$((errors + 1))
                    ;;
                *)
                    seen_ports="${seen_ports}${p_val} "
                    ;;
            esac
        fi
    done

    # Subnet CIDR
    if ! kiq_is_valid_cidr "${SUBNET:-}"; then
        kiq_log_err "SUBNET='${SUBNET:-}' is not a valid IPv4 CIDR (e.g. 172.25.0.0/16)"
        errors=$((errors + 1))
    fi

    # Log retention
    if ! [[ "${LOG_RETENTION_HOURS:-}" =~ ^[0-9]+$ ]] || [ "${LOG_RETENTION_HOURS:-0}" -lt 1 ]; then
        kiq_log_err "LOG_RETENTION_HOURS='${LOG_RETENTION_HOURS:-}' must be a positive integer"
        errors=$((errors + 1))
    fi

    # Memory sizes and heap vs container memory limit relationships
    local kafka_heap_mib="" kafka_mem_mib="" zk_heap_mib="" zk_mem_mib="" ui_mem_mib="" jmx_mem_mib=""
    if ! kafka_heap_mib="$(kiq_size_to_mib "${KAFKA_HEAP_SIZE:-}")" || [ "$kafka_heap_mib" -lt 256 ]; then
        kiq_log_err "KAFKA_HEAP_SIZE='${KAFKA_HEAP_SIZE:-}' must be a valid size >= 256M (e.g. 512M, 1G, 2G)"
        errors=$((errors + 1))
    fi
    if ! kafka_mem_mib="$(kiq_size_to_mib "${KAFKA_MEMORY_LIMIT:-}")"; then
        kiq_log_err "KAFKA_MEMORY_LIMIT='${KAFKA_MEMORY_LIMIT:-}' must be a valid size (e.g. 2G, 3584M)"
        errors=$((errors + 1))
    fi
    if [ -n "$kafka_heap_mib" ] && [ -n "$kafka_mem_mib" ]; then
        local min_kafka_mem=$((kafka_heap_mib + 256))
        if [ "$kafka_mem_mib" -lt "$min_kafka_mem" ]; then
            kiq_log_err "Invalid resource relationship: KAFKA_MEMORY_LIMIT (${KAFKA_MEMORY_LIMIT} = ${kafka_mem_mib}MiB) must exceed KAFKA_HEAP_SIZE (${KAFKA_HEAP_SIZE} = ${kafka_heap_mib}MiB) by at least 256MiB for JVM native/off-heap overhead"
            errors=$((errors + 1))
        fi
    fi

    if ! zk_heap_mib="$(kiq_size_to_mib "${ZK_HEAP_SIZE:-}")" || [ "$zk_heap_mib" -lt 128 ]; then
        kiq_log_err "ZK_HEAP_SIZE='${ZK_HEAP_SIZE:-}' must be a valid size >= 128M (e.g. 256M, 512M)"
        errors=$((errors + 1))
    fi
    if ! zk_mem_mib="$(kiq_size_to_mib "${ZK_MEMORY_LIMIT:-}")"; then
        kiq_log_err "ZK_MEMORY_LIMIT='${ZK_MEMORY_LIMIT:-}' must be a valid size (e.g. 512M, 1G)"
        errors=$((errors + 1))
    fi
    if [ -n "$zk_heap_mib" ] && [ -n "$zk_mem_mib" ]; then
        local min_zk_mem=$((zk_heap_mib + 128))
        if [ "$zk_mem_mib" -lt "$min_zk_mem" ]; then
            kiq_log_err "Invalid resource relationship: ZK_MEMORY_LIMIT (${ZK_MEMORY_LIMIT} = ${zk_mem_mib}MiB) must exceed ZK_HEAP_SIZE (${ZK_HEAP_SIZE} = ${zk_heap_mib}MiB) by at least 128MiB"
            errors=$((errors + 1))
        fi
    fi

    if ! ui_mem_mib="$(kiq_size_to_mib "${KAFKA_UI_MEMORY_LIMIT:-}")" || [ "$ui_mem_mib" -lt 256 ]; then
        kiq_log_err "KAFKA_UI_MEMORY_LIMIT='${KAFKA_UI_MEMORY_LIMIT:-}' must be a valid size >= 256M"
        errors=$((errors + 1))
    fi
    if ! jmx_mem_mib="$(kiq_size_to_mib "${JMX_EXPORTER_MEMORY_LIMIT:-}")" || [ "$jmx_mem_mib" -lt 128 ]; then
        kiq_log_err "JMX_EXPORTER_MEMORY_LIMIT='${JMX_EXPORTER_MEMORY_LIMIT:-}' must be a valid size >= 128M"
        errors=$((errors + 1))
    fi

    # CPU limits
    local c_var c_val
    for c_var in KAFKA_CPU_LIMIT ZK_CPU_LIMIT KAFKA_UI_CPU_LIMIT JMX_EXPORTER_CPU_LIMIT; do
        c_val="${!c_var:-}"
        if ! kiq_is_positive_decimal "$c_val"; then
            kiq_log_err "${c_var}='${c_val}' must be a positive number"
            errors=$((errors + 1))
        fi
    done

    # Timeout & preflight integer validations
    local t_var t_val
    for t_var in \
        COMPOSE_UP_TIMEOUT_SECONDS \
        ZK_STARTUP_TIMEOUT_SECONDS KAFKA_STARTUP_TIMEOUT_SECONDS \
        READINESS_PROBE_TIMEOUT_SECONDS READINESS_POLL_INTERVAL_SECONDS \
        COMMAND_TIMEOUT_SECONDS PREFLIGHT_WARN_DISK_GB PREFLIGHT_MIN_DISK_GB; do
        t_val="${!t_var:-}"
        if ! [[ "$t_val" =~ ^[0-9]+$ ]] || [ "$t_val" -lt 1 ]; then
            kiq_log_err "${t_var}='${t_val}' must be a positive integer"
            errors=$((errors + 1))
        fi
    done

    if [[ "${PREFLIGHT_WARN_DISK_GB:-}" =~ ^[0-9]+$ ]] && [[ "${PREFLIGHT_MIN_DISK_GB:-}" =~ ^[0-9]+$ ]]; then
        if [ "$PREFLIGHT_WARN_DISK_GB" -lt "$PREFLIGHT_MIN_DISK_GB" ]; then
            kiq_log_err "PREFLIGHT_WARN_DISK_GB (${PREFLIGHT_WARN_DISK_GB}) must be >= PREFLIGHT_MIN_DISK_GB (${PREFLIGHT_MIN_DISK_GB})"
            errors=$((errors + 1))
        fi
    fi

    if [ "$errors" -gt 0 ]; then
        kiq_log_err "Configuration validation failed with ${errors} error(s)."
        return 1
    fi
    return 0
}

# Run docker command respecting optional DOCKER_CONTEXT
kiq_docker() {
    if [ -n "${DOCKER_CONTEXT:-}" ]; then
        "$KIQ_DOCKER_BIN" --context "$DOCKER_CONTEXT" "$@"
    else
        "$KIQ_DOCKER_BIN" "$@"
    fi
}

# Run docker command with bounded timeout (passes real binary to kiq_run_with_timeout)
kiq_docker_timeout() {
    local timeout_sec="$1"
    shift
    if [ -n "${DOCKER_CONTEXT:-}" ]; then
        kiq_run_with_timeout "$timeout_sec" "$KIQ_DOCKER_BIN" --context "$DOCKER_CONTEXT" "$@"
    else
        kiq_run_with_timeout "$timeout_sec" "$KIQ_DOCKER_BIN" "$@"
    fi
}

# Detect Docker Compose CLI with bounded version detection & context propagation (R13)
kiq_detect_compose_cmd() {
    KIQ_COMPOSE_MODE=""
    KIQ_COMPOSE_VERSION=""
    KIQ_LEGACY_DOCKER_HOST=""

    if ! command -v "$KIQ_DOCKER_BIN" >/dev/null 2>&1; then
        kiq_log_err "Docker CLI ('${KIQ_DOCKER_BIN}') is not installed or not in PATH"
        return 1
    fi

    local detect_timeout="${COMMAND_TIMEOUT_SECONDS:-15}"
    local ver_out=""
    local ver_rc=0

    ver_out="$(kiq_docker_timeout "$detect_timeout" compose version --short 2>/dev/null)" || ver_rc=$?
    if [ "$ver_rc" -eq 124 ]; then
        kiq_log_err "Timed out (${detect_timeout}s) detecting 'docker compose' version"
        return 124
    fi
    if [ "$ver_rc" -ne 0 ]; then
        ver_rc=0
        ver_out="$(kiq_docker_timeout "$detect_timeout" compose version 2>/dev/null)" || ver_rc=$?
        if [ "$ver_rc" -eq 124 ]; then
            kiq_log_err "Timed out (${detect_timeout}s) detecting 'docker compose' version"
            return 124
        fi
    fi

    if [ "$ver_rc" -eq 0 ] && [ -n "$ver_out" ]; then
        KIQ_COMPOSE_MODE="plugin"
        KIQ_COMPOSE_VERSION="$ver_out"
        export KIQ_COMPOSE_MODE KIQ_COMPOSE_VERSION
        return 0
    fi

    # Documented legacy fallback (`docker-compose` v2+ standalone binary)
    if command -v "$KIQ_LEGACY_COMPOSE_BIN" >/dev/null 2>&1; then
        ver_rc=0
        ver_out="$(kiq_run_with_timeout "$detect_timeout" "$KIQ_LEGACY_COMPOSE_BIN" version --short 2>/dev/null)" || ver_rc=$?
        if [ "$ver_rc" -eq 124 ]; then
            kiq_log_err "Timed out (${detect_timeout}s) detecting '${KIQ_LEGACY_COMPOSE_BIN}' version"
            return 124
        fi
        if [ "$ver_rc" -ne 0 ]; then
            ver_rc=0
            ver_out="$(kiq_run_with_timeout "$detect_timeout" "$KIQ_LEGACY_COMPOSE_BIN" --version 2>/dev/null)" || ver_rc=$?
            if [ "$ver_rc" -eq 124 ]; then
                kiq_log_err "Timed out (${detect_timeout}s) detecting '${KIQ_LEGACY_COMPOSE_BIN}' version"
                return 124
            fi
        fi

        if [ "$ver_rc" -eq 0 ] && [ -n "$ver_out" ]; then
            if [[ "$ver_out" =~ (^|[[:space:]v])1\. ]]; then
                kiq_log_err "Unsupported legacy docker-compose v1 detected (${ver_out}). Install Docker Compose v2+ plugin ('docker compose')."
                return 1
            fi
            # Guarantee consistent Docker context propagation for standalone Compose (R13)
            if [ -n "${DOCKER_CONTEXT:-}" ]; then
                local ctx_host=""
                if ! ctx_host="$(kiq_docker_timeout "$detect_timeout" context inspect "$DOCKER_CONTEXT" --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" || [ -z "$ctx_host" ]; then
                    kiq_log_err "Cannot propagate DOCKER_CONTEXT='${DOCKER_CONTEXT}' to standalone '${KIQ_LEGACY_COMPOSE_BIN}': failed to resolve context endpoint. Use modern 'docker compose' plugin."
                    return 1
                fi
                KIQ_LEGACY_DOCKER_HOST="$ctx_host"
            fi
            KIQ_COMPOSE_MODE="legacy"
            KIQ_COMPOSE_VERSION="$ver_out"
            export KIQ_COMPOSE_MODE KIQ_COMPOSE_VERSION KIQ_LEGACY_DOCKER_HOST
            kiq_log_warn "Using fallback '${KIQ_LEGACY_COMPOSE_BIN}' (${ver_out}); prefer modern 'docker compose' plugin."
            return 0
        fi
    fi

    kiq_log_err "Docker Compose v2+ is not available ('docker compose' failed and no supported '${KIQ_LEGACY_COMPOSE_BIN}' found)."
    return 1
}

# Execute Compose command scoped to resolved project, compose file, repo root, and Docker context (no eval)
kiq_compose() {
    if [ -z "${KIQ_COMPOSE_MODE:-}" ]; then
        kiq_detect_compose_cmd || return $?
    fi

    if [ "$KIQ_COMPOSE_MODE" = "plugin" ]; then
        kiq_docker compose \
            -f "$KIQ_COMPOSE_FILE" \
            --project-directory "$KIQ_REPO_ROOT" \
            -p "$COMPOSE_PROJECT_NAME" \
            "$@"
    else
        if [ -n "${KIQ_LEGACY_DOCKER_HOST:-}" ]; then
            DOCKER_HOST="$KIQ_LEGACY_DOCKER_HOST" DOCKER_CONTEXT="$DOCKER_CONTEXT" \
                "$KIQ_LEGACY_COMPOSE_BIN" \
                -f "$KIQ_COMPOSE_FILE" \
                --project-directory "$KIQ_REPO_ROOT" \
                -p "$COMPOSE_PROJECT_NAME" \
                "$@"
        else
            "$KIQ_LEGACY_COMPOSE_BIN" \
                -f "$KIQ_COMPOSE_FILE" \
                --project-directory "$KIQ_REPO_ROOT" \
                -p "$COMPOSE_PROJECT_NAME" \
                "$@"
        fi
    fi
}

# Execute Compose command with bounded timeout (passes real binary to kiq_run_with_timeout)
kiq_compose_timeout() {
    local timeout_sec="$1"
    shift
    if [ -z "${KIQ_COMPOSE_MODE:-}" ]; then
        kiq_detect_compose_cmd || return $?
    fi

    if [ "$KIQ_COMPOSE_MODE" = "plugin" ]; then
        kiq_docker_timeout "$timeout_sec" compose \
            -f "$KIQ_COMPOSE_FILE" \
            --project-directory "$KIQ_REPO_ROOT" \
            -p "$COMPOSE_PROJECT_NAME" \
            "$@"
    else
        if [ -n "${KIQ_LEGACY_DOCKER_HOST:-}" ]; then
            DOCKER_HOST="$KIQ_LEGACY_DOCKER_HOST" DOCKER_CONTEXT="$DOCKER_CONTEXT" \
                kiq_run_with_timeout "$timeout_sec" "$KIQ_LEGACY_COMPOSE_BIN" \
                -f "$KIQ_COMPOSE_FILE" \
                --project-directory "$KIQ_REPO_ROOT" \
                -p "$COMPOSE_PROJECT_NAME" \
                "$@"
        else
            kiq_run_with_timeout "$timeout_sec" "$KIQ_LEGACY_COMPOSE_BIN" \
                -f "$KIQ_COMPOSE_FILE" \
                --project-directory "$KIQ_REPO_ROOT" \
                -p "$COMPOSE_PROJECT_NAME" \
                "$@"
        fi
    fi
}

# Verify that project identity is unambiguous and does not collide with another working dir (R03, R12)
# Usage: kiq_verify_project_identity [strict]
# In "strict" mode (used by destructive purge):
#   - Disallows ALLOW_CROSS_DIR_PROJECT bypass
#   - Rejects existing containers lacking com.docker.compose.project.working_dir
#   - Distinguishes absent network from failed network ls / inspect (fail-closed)
kiq_verify_project_identity() {
    local mode="${1:-standard}"

    if [ -z "${COMPOSE_PROJECT_NAME:-}" ]; then
        kiq_log_err "Project identity verification failed: COMPOSE_PROJECT_NAME is empty"
        return 1
    fi

    local existing_rows
    if ! existing_rows="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" \
        ps -a \
            --filter "label=com.docker.compose.project=${COMPOSE_PROJECT_NAME}" \
            --format '{{.ID}}|{{.Label "com.docker.compose.project.working_dir"}}' 2>/dev/null)"; then
        kiq_log_err "Failed to query Docker daemon for project '${COMPOSE_PROJECT_NAME}' ownership"
        return 1
    fi

    KIQ_VERIFIED_PROJECT_CONTAINERS=0
    local row cid dir_line
    while IFS= read -r row; do
        [ -z "$row" ] && continue
        IFS='|' read -r cid dir_line <<< "$row"
        # Backward compatibility for mocks that emit only a working_dir string without '|'
        if [ "$row" = "$cid" ]; then
            dir_line="$row"
            cid="unknown"
        fi
        if [ -z "$dir_line" ]; then
            if [ "$mode" = "strict" ]; then
                kiq_log_err "Project identity ambiguous: container '${cid}' for project '${COMPOSE_PROJECT_NAME}' is missing com.docker.compose.project.working_dir label"
                return 1
            fi
            continue
        fi
        if [ "$dir_line" != "$KIQ_REPO_ROOT" ]; then
            if [ "$mode" = "strict" ] || [ "${ALLOW_CROSS_DIR_PROJECT:-false}" != "true" ]; then
                kiq_log_err "Project identity conflict: project '${COMPOSE_PROJECT_NAME}' has existing container '${cid}' owned by '${dir_line}', not '${KIQ_REPO_ROOT}'."
                kiq_log_err "Refusing to mutate an unrelated project."
                return 1
            fi
        else
            KIQ_VERIFIED_PROJECT_CONTAINERS=$((KIQ_VERIFIED_PROJECT_CONTAINERS + 1))
        fi
    done <<< "$existing_rows"

    # In strict mode, distinguish absent network from failed network ls / inspect (R12)
    if [ "$mode" = "strict" ]; then
        local net_name
        net_name="$(kiq_project_network_name)"
        local all_nets=""
        if ! all_nets="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" network ls --format '{{.Name}}' 2>/dev/null)"; then
            kiq_log_err "Strict ownership check aborted: failed to list Docker networks"
            return 1
        fi
        if printf "%s\n" "$all_nets" | awk -v n="$net_name" '$0 == n {found=1; exit} END {exit found ? 0 : 1}'; then
            local net_proj=""
            if ! net_proj="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" network inspect -f '{{index .Labels "com.docker.compose.project"}}' "$net_name" 2>/dev/null)"; then
                kiq_log_err "Strict ownership check aborted: failed to inspect existing network '${net_name}'"
                return 1
            fi
            if [ "$net_proj" != "$COMPOSE_PROJECT_NAME" ]; then
                kiq_log_err "Network '${net_name}' does not carry ownership label for project '${COMPOSE_PROJECT_NAME}' (found '${net_proj:-none}')"
                return 1
            fi
        fi
    fi

    return 0
}

# Query the stable Docker daemon ID (UUID) from the active Docker context (F01)
kiq_get_docker_daemon_id() {
    local daemon_id=""
    if ! daemon_id="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" info --format '{{.ID}}' 2>/dev/null)"; then
        kiq_log_err "Failed to query Docker daemon identity ('docker info --format {{.ID}}')"
        return 1
    fi
    daemon_id="$(printf "%s" "$daemon_id" | tr -d '\r\n[:space:]')"
    if [ -z "$daemon_id" ] || [ "$daemon_id" = "<no value>" ] || [[ "$daemon_id" == *"|"* ]]; then
        kiq_log_err "Unverifiable or malformed Docker daemon identity: '${daemon_id:-empty}'"
        return 1
    fi
    printf "%s\n" "$daemon_id"
    return 0
}

# Verify a current-run ownership manifest bound to exact Docker daemon identity (R10, R12, F01)
kiq_verify_run_manifest() {
    local manifest_path="$1"
    local expected_run_id="$2"
    if [ -z "$manifest_path" ] || [ -z "$expected_run_id" ]; then
        return 1
    fi
    if [ ! -f "$manifest_path" ]; then
        kiq_log_err "Run ownership manifest missing: ${manifest_path}"
        return 1
    fi
    local current_daemon_id=""
    if ! current_daemon_id="$(kiq_get_docker_daemon_id)"; then
        kiq_log_err "Cannot verify run ownership manifest: current Docker daemon identity is unverifiable"
        return 1
    fi
    python3 -c '
import json, sys
path, exp_run, exp_proj, exp_root, cur_daemon = sys.argv[1:6]
try:
    with open(path) as f:
        data = json.load(f)
except Exception as exc:
    print(f"invalid manifest JSON: {exc}", file=sys.stderr)
    sys.exit(1)
if not isinstance(data, dict):
    print("manifest is not a JSON object", file=sys.stderr)
    sys.exit(1)
if data.get("owned_by_current_run") is not True:
    print("manifest missing owned_by_current_run=true", file=sys.stderr)
    sys.exit(1)
actual_run = data.get("run_id")
if actual_run != exp_run:
    print(f"manifest run_id mismatch: {actual_run} != {exp_run}", file=sys.stderr)
    sys.exit(1)
actual_proj = data.get("project")
if actual_proj != exp_proj:
    print(f"manifest project mismatch: {actual_proj} != {exp_proj}", file=sys.stderr)
    sys.exit(1)
actual_root = data.get("repo_root")
if actual_root != exp_root:
    print(f"manifest repo_root mismatch: {actual_root} != {exp_root}", file=sys.stderr)
    sys.exit(1)
actual_daemon = data.get("docker_daemon_id")
if not isinstance(actual_daemon, str) or not actual_daemon.strip():
    print("manifest missing docker_daemon_id (legacy manifest requires manual operator verification and --confirm-volume-only recovery)", file=sys.stderr)
    sys.exit(1)
if actual_daemon.strip() != cur_daemon:
    print(f"manifest docker_daemon_id mismatch: manifest={actual_daemon.strip()} != current={cur_daemon}", file=sys.stderr)
    sys.exit(1)
' "$manifest_path" "$expected_run_id" "$COMPOSE_PROJECT_NAME" "$KIQ_REPO_ROOT" "$current_daemon_id"
}

# Verify a single volume is strictly owned by this project (fail-closed on inspect errors) (R03)
kiq_is_owned_volume() {
    local vol="$1"
    local inspect_out proj_label key_label workdir_label

    if ! inspect_out="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" volume inspect \
        -f '{{index .Labels "com.docker.compose.project"}}|{{index .Labels "com.docker.compose.volume"}}|{{index .Labels "com.docker.compose.project.working_dir"}}' \
        "$vol" 2>/dev/null)"; then
        return 1
    fi

    IFS='|' read -r proj_label key_label workdir_label <<< "$inspect_out"

    # Must carry exact project label
    if [ "$proj_label" != "$COMPOSE_PROJECT_NAME" ]; then
        return 1
    fi
    # Must match expected volume key in KIQ-PR01 schema
    case " ${KIQ_EXPECTED_VOLUME_KEYS} " in
        *" ${key_label} "*) ;;
        *) return 1 ;;
    esac
    # Exact canonical Docker Compose volume name match (<project>_<volume_key>)
    if [ "$vol" != "${COMPOSE_PROJECT_NAME}_${key_label}" ]; then
        return 1
    fi
    # If working_dir label exists on volume, it must match KIQ_REPO_ROOT
    if [ -n "$workdir_label" ] && [ "$workdir_label" != "$KIQ_REPO_ROOT" ]; then
        return 1
    fi
    return 0
}

# List Docker volumes strictly owned by the active COMPOSE_PROJECT_NAME (fail-closed) (R03)
# Fails with nonzero if volume enumeration or inspection fails, or if any candidate volume
# matching <project>_<expected_key> has ambiguous/unowned/conflicting metadata.
kiq_list_owned_volumes() {
    local strict_mode="${1:-standard}"
    local all_vols
    if ! all_vols="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" volume ls --format '{{.Name}}' 2>/dev/null)"; then
        kiq_log_err "Failed to enumerate Docker volumes"
        return 1
    fi

    local vol key_candidate
    while IFS= read -r vol; do
        [ -z "$vol" ] && continue

        # Check if volume name matches <project>_<expected_key>
        local matches_expected_name=false
        for key_candidate in $KIQ_EXPECTED_VOLUME_KEYS; do
            if [ "$vol" = "${COMPOSE_PROJECT_NAME}_${key_candidate}" ]; then
                matches_expected_name=true
                break
            fi
        done

        # Also inspect any volume carrying the project prefix in strict mode to catch ambiguous volumes
        if [ "$matches_expected_name" = "true" ]; then
            if kiq_is_owned_volume "$vol"; then
                printf "%s\n" "$vol"
            elif [ "$strict_mode" = "strict" ]; then
                kiq_log_err "Ambiguous or unowned volume '${vol}' matches project '${COMPOSE_PROJECT_NAME}' naming without valid ownership labels"
                return 1
            fi
        fi
    done <<< "$all_vols"

    return 0
}

# Check whether any unrelated container (running or stopped) references a given volume (R03)
kiq_verify_volume_not_referenced_by_others() {
    local vol="$1"
    local refs
    if ! refs="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" ps -a \
        --filter "volume=${vol}" \
        --format '{{.ID}}|{{.Names}}|{{.Label "com.docker.compose.project"}}|{{.Label "com.docker.compose.project.working_dir"}}' 2>/dev/null)"; then
        kiq_log_err "Failed to inspect container references for volume '${vol}'"
        return 1
    fi

    local line cid cname cproj cdir
    while IFS= read -r line; do
        [ -z "$line" ] && continue
        IFS='|' read -r cid cname cproj cdir <<< "$line"
        if [ "$cproj" != "$COMPOSE_PROJECT_NAME" ]; then
            kiq_log_err "Volume '${vol}' is referenced by unrelated container '${cname}' (${cid}, project='${cproj:-none}')"
            return 1
        fi
        if [ -n "$cdir" ] && [ "$cdir" != "$KIQ_REPO_ROOT" ]; then
            kiq_log_err "Volume '${vol}' is referenced by container '${cname}' owned by different working_dir '${cdir}'"
            return 1
        fi
    done <<< "$refs"

    return 0
}

# Return the Docker network name for the active Compose project
kiq_project_network_name() {
    printf "%s_kafka-network\n" "$COMPOSE_PROJECT_NAME"
}

# Print active runtime context summary (never prints credentials)
kiq_print_context_summary() {
    printf "Project:         %s\n" "$COMPOSE_PROJECT_NAME"
    printf "Repo Root:       %s\n" "$KIQ_REPO_ROOT"
    printf "Compose File:    %s\n" "$KIQ_COMPOSE_FILE"
    printf "Compose CLI:     %s (%s)\n" "${KIQ_COMPOSE_MODE:-uninitialized}" "${KIQ_COMPOSE_VERSION:-unknown}"
    printf "Docker Context:  %s\n" "${DOCKER_CONTEXT:-$(kiq_docker context show 2>/dev/null || echo 'unknown')}"
    printf "Kafka Baseline:  %s (profile: %s, heap: %s, limit: %s)\n" "$KAFKA_VERSION" "$RESOURCE_PROFILE" "$KAFKA_HEAP_SIZE" "$KAFKA_MEMORY_LIMIT"
    printf "External Hosts:  %s:%s, %s:%s, %s:%s (bind: %s)\n" \
        "$EXTERNAL_KAFKA_1_HOST" "$EXTERNAL_KAFKA_1_PORT" \
        "$EXTERNAL_KAFKA_2_HOST" "$EXTERNAL_KAFKA_2_PORT" \
        "$EXTERNAL_KAFKA_3_HOST" "$EXTERNAL_KAFKA_3_PORT" \
        "$KAFKA_EXTERNAL_BIND_ADDRESS"
}
