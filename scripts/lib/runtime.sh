#!/usr/bin/env bash
# ==============================================================================
# Shared Runtime & Configuration Library for Kafka Infrastructure Qualification
# (KIQ-PR01)
#
# Compatibility: Bash 3.2+ (macOS default) and Bash 4+/5+ (Linux)
# Safety rules:
#   - Never executes .env files via `source` or `eval`.
#   - Never uses `((var++))` under `set -e`.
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

# All supported configuration keys in the PR01 configuration contract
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

# Portable bounded command execution (returns command exit code, or 124 on timeout)
kiq_run_with_timeout() {
    local timeout_sec="$1"
    shift

    if ! [[ "$timeout_sec" =~ ^[0-9]+$ ]] || [ "$timeout_sec" -le 0 ]; then
        kiq_log_err "Invalid timeout value: '${timeout_sec}'"
        return 2
    fi

    if command -v timeout >/dev/null 2>&1; then
        timeout "$timeout_sec" "$@"
        return $?
    fi

    if command -v gtimeout >/dev/null 2>&1; then
        gtimeout "$timeout_sec" "$@"
        return $?
    fi

    if command -v python3 >/dev/null 2>&1; then
        python3 - "$timeout_sec" "$@" <<'PYEOF'
import os
import signal
import subprocess
import sys

timeout_sec = int(sys.argv[1])
cmd = sys.argv[2:]
proc = subprocess.Popen(cmd, start_new_session=True)
try:
    sys.exit(proc.wait(timeout=timeout_sec))
except subprocess.TimeoutExpired:
    try:
        os.killpg(proc.pid, signal.SIGTERM)
    except ProcessLookupError:
        pass
    try:
        proc.wait(timeout=2)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    sys.exit(124)
PYEOF
        return $?
    fi

    # Pure POSIX/Bash fallback watchdog
    "$@" &
    local cmd_pid=$!
    (
        sleep "$timeout_sec"
        kill -TERM "$cmd_pid" 2>/dev/null || true
        sleep 1
        kill -KILL "$cmd_pid" 2>/dev/null || true
    ) &
    local watcher_pid=$!

    local rc=0
    if wait "$cmd_pid" 2>/dev/null; then
        rc=0
    else
        rc=$?
    fi
    kill "$watcher_pid" 2>/dev/null || true
    wait "$watcher_pid" 2>/dev/null || true

    # If terminated by SIGTERM (143) or SIGKILL (137), normalize to timeout code 124
    if [ "$rc" -eq 143 ] || [ "$rc" -eq 137 ]; then
        return 124
    fi
    return "$rc"
}

# Safe integer increment helper (never triggers set -e when starting from 0)
kiq_inc() {
    local current="${1:-0}"
    printf "%d\n" "$((current + 1))"
}

# Safe .env file parser: reads KEY=VALUE pairs without executing shell code.
# Usage: kiq_parse_env_file <file_path> <mode: fill_unset|override_file_layer>
# Note: Caller shell overrides captured in _KIQ_SHELL_OVERRIDES always win.
_kiq_is_shell_overridden() {
    local key="$1"
    case " ${_KIQ_SHELL_OVERRIDES:-} " in
        *" ${key} "*) return 0 ;;
        *) return 1 ;;
    esac
}

kiq_parse_env_file() {
    local env_file="$1"
    if [ ! -f "$env_file" ]; then
        kiq_log_err "Environment file not found: ${env_file}"
        return 1
    fi

    local line_num=0
    local raw_line line key val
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

        # Reject shell command substitution constructs in env values
        case "$val" in
            *'$('*|*'`'*)
                kiq_log_err "Disallowed command substitution syntax for '${key}' in ${env_file}:${line_num}"
                return 1
                ;;
        esac

        # Process shell overrides always have highest precedence
        if _kiq_is_shell_overridden "$key"; then
            continue
        fi

        printf -v "$key" '%s' "$val"
        export "$key"
    done < "$env_file"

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
        local profile_file="${KIQ_REPO_ROOT}/config/profiles/${PROFILE}.env"
        if [ ! -f "$profile_file" ]; then
            kiq_log_err "Unknown resource profile '${PROFILE}' (expected ${profile_file})"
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

    # Layer 5: Built-in safe defaults for anything still unset
    : "${COMPOSE_PROJECT_NAME:=kafka-prod-cluster}"
    : "${KAFKA_VERSION:=7.5.0}"
    : "${KAFKA_UI_IMAGE:=provectuslabs/kafka-ui:v0.7.2}"
    : "${JMX_EXPORTER_IMAGE:=bitnamilegacy/jmx-exporter:1.4.0}"

    : "${EXTERNAL_KAFKA_1_HOST:=localhost}"
    : "${EXTERNAL_KAFKA_2_HOST:=localhost}"
    : "${EXTERNAL_KAFKA_3_HOST:=localhost}"
    : "${EXTERNAL_KAFKA_1_PORT:=9092}"
    : "${EXTERNAL_KAFKA_2_PORT:=9093}"
    : "${EXTERNAL_KAFKA_3_PORT:=9094}"
    : "${KAFKA_EXTERNAL_BIND_ADDRESS:=127.0.0.1}"
    : "${LOCAL_ADMIN_BIND_ADDRESS:=127.0.0.1}"

    : "${ZK_1_HOST_PORT:=2181}"
    : "${ZK_2_HOST_PORT:=2182}"
    : "${ZK_3_HOST_PORT:=2183}"
    : "${KAFKA_1_JMX_HOST_PORT:=9999}"
    : "${KAFKA_2_JMX_HOST_PORT:=10000}"
    : "${KAFKA_3_JMX_HOST_PORT:=10001}"
    : "${KAFKA_UI_HOST_PORT:=8080}"
    : "${JMX_EXPORTER_HOST_PORT:=5556}"

    : "${RESOURCE_PROFILE:=local-dev}"
    : "${KAFKA_HEAP_SIZE:=1G}"
    : "${KAFKA_MEMORY_LIMIT:=2G}"
    : "${KAFKA_CPU_LIMIT:=2.0}"
    : "${ZK_HEAP_SIZE:=256M}"
    : "${ZK_MEMORY_LIMIT:=512M}"
    : "${ZK_CPU_LIMIT:=0.5}"
    : "${KAFKA_UI_MEMORY_LIMIT:=512M}"
    : "${KAFKA_UI_CPU_LIMIT:=0.5}"
    : "${JMX_EXPORTER_MEMORY_LIMIT:=256M}"
    : "${JMX_EXPORTER_CPU_LIMIT:=0.25}"

    : "${LOG_RETENTION_HOURS:=168}"
    : "${SUBNET:=172.25.0.0/16}"

    : "${ZK_STARTUP_TIMEOUT_SECONDS:=120}"
    : "${KAFKA_STARTUP_TIMEOUT_SECONDS:=240}"
    : "${READINESS_PROBE_TIMEOUT_SECONDS:=90}"
    : "${READINESS_POLL_INTERVAL_SECONDS:=2}"
    : "${COMMAND_TIMEOUT_SECONDS:=15}"
    : "${PREFLIGHT_WARN_DISK_GB:=10}"
    : "${PREFLIGHT_MIN_DISK_GB:=2}"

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

# Detect Docker Compose CLI (prefer modern `docker compose`, allow documented legacy fallback)
kiq_detect_compose_cmd() {
    KIQ_COMPOSE_MODE=""
    KIQ_COMPOSE_VERSION=""

    if ! command -v "$KIQ_DOCKER_BIN" >/dev/null 2>&1; then
        kiq_log_err "Docker CLI ('${KIQ_DOCKER_BIN}') is not installed or not in PATH"
        return 1
    fi

    local ver_out=""
    if ver_out="$(kiq_docker compose version --short 2>/dev/null)" || ver_out="$(kiq_docker compose version 2>/dev/null)"; then
        KIQ_COMPOSE_MODE="plugin"
        KIQ_COMPOSE_VERSION="$ver_out"
        export KIQ_COMPOSE_MODE KIQ_COMPOSE_VERSION
        return 0
    fi

    # Documented legacy fallback (`docker-compose` v2+ standalone binary)
    if command -v "$KIQ_LEGACY_COMPOSE_BIN" >/dev/null 2>&1; then
        if ver_out="$("$KIQ_LEGACY_COMPOSE_BIN" version --short 2>/dev/null)" || ver_out="$("$KIQ_LEGACY_COMPOSE_BIN" --version 2>/dev/null)"; then
            # Reject unsupported legacy Compose v1.x (lacks modern Compose Spec support)
            if [[ "$ver_out" =~ (^|[[:space:]v])1\. ]]; then
                kiq_log_err "Unsupported legacy docker-compose v1 detected (${ver_out}). Install Docker Compose v2+ plugin ('docker compose')."
                return 1
            fi
            KIQ_COMPOSE_MODE="legacy"
            KIQ_COMPOSE_VERSION="$ver_out"
            export KIQ_COMPOSE_MODE KIQ_COMPOSE_VERSION
            kiq_log_warn "Using fallback '${KIQ_LEGACY_COMPOSE_BIN}' (${ver_out}); prefer modern 'docker compose' plugin."
            return 0
        fi
    fi

    kiq_log_err "Docker Compose v2+ is not available ('docker compose' failed and no supported '${KIQ_LEGACY_COMPOSE_BIN}' found)."
    return 1
}

# Execute Compose command scoped to resolved project, compose file, and repo root (no eval)
kiq_compose() {
    if [ -z "${KIQ_COMPOSE_MODE:-}" ]; then
        kiq_detect_compose_cmd || return 1
    fi

    if [ "$KIQ_COMPOSE_MODE" = "plugin" ]; then
        kiq_docker compose \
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
}

# Execute Compose command with bounded timeout (passes real binary to kiq_run_with_timeout)
kiq_compose_timeout() {
    local timeout_sec="$1"
    shift
    if [ -z "${KIQ_COMPOSE_MODE:-}" ]; then
        kiq_detect_compose_cmd || return 1
    fi

    if [ "$KIQ_COMPOSE_MODE" = "plugin" ]; then
        kiq_docker_timeout "$timeout_sec" compose \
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
}

# Verify that project identity is unambiguous and does not collide with another working dir
kiq_verify_project_identity() {
    if [ -z "${COMPOSE_PROJECT_NAME:-}" ]; then
        kiq_log_err "Project identity verification failed: COMPOSE_PROJECT_NAME is empty"
        return 1
    fi

    local existing_dirs
    if ! existing_dirs="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" \
        ps -a \
            --filter "label=com.docker.compose.project=${COMPOSE_PROJECT_NAME}" \
            --format '{{.Label "com.docker.compose.project.working_dir"}}' 2>/dev/null)"; then
        kiq_log_err "Failed to query Docker daemon for project '${COMPOSE_PROJECT_NAME}' ownership"
        return 1
    fi

    local dir_line
    while IFS= read -r dir_line; do
        [ -z "$dir_line" ] && continue
        if [ "$dir_line" != "$KIQ_REPO_ROOT" ] && [ "${ALLOW_CROSS_DIR_PROJECT:-false}" != "true" ]; then
            kiq_log_err "Project identity conflict: project '${COMPOSE_PROJECT_NAME}' has existing containers owned by '${dir_line}', not '${KIQ_REPO_ROOT}'."
            kiq_log_err "Refusing to mutate an unrelated project. Use a distinct COMPOSE_PROJECT_NAME or set ALLOW_CROSS_DIR_PROJECT=true if intentional."
            return 1
        fi
    done <<< "$existing_dirs"

    return 0
}

# List Docker volumes strictly owned by the active COMPOSE_PROJECT_NAME and matching expected volume keys
kiq_list_owned_volumes() {
    local vol_names
    if ! vol_names="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" \
        volume ls \
            --filter "label=com.docker.compose.project=${COMPOSE_PROJECT_NAME}" \
            --format '{{.Name}}' 2>/dev/null)"; then
        return 1
    fi

    local vol proj_label key_label
    while IFS= read -r vol; do
        [ -z "$vol" ] && continue
        # Must match <project>_<volume_key> naming
        case "$vol" in
            "${COMPOSE_PROJECT_NAME}_"*) ;;
            *) continue ;;
        esac

        proj_label="$(kiq_docker volume inspect -f '{{index .Labels "com.docker.compose.project"}}' "$vol" 2>/dev/null || true)"
        key_label="$(kiq_docker volume inspect -f '{{index .Labels "com.docker.compose.volume"}}' "$vol" 2>/dev/null || true)"

        if [ "$proj_label" != "$COMPOSE_PROJECT_NAME" ]; then
            continue
        fi

        case " ${KIQ_EXPECTED_VOLUME_KEYS} " in
            *" ${key_label} "*)
                printf "%s\n" "$vol"
                ;;
        esac
    done <<< "$vol_names"
}

# Check if a named volume is strictly owned by this project (used by purge guard)
kiq_is_owned_volume() {
    local vol="$1"
    local proj_label key_label
    proj_label="$(kiq_docker volume inspect -f '{{index .Labels "com.docker.compose.project"}}' "$vol" 2>/dev/null || true)"
    key_label="$(kiq_docker volume inspect -f '{{index .Labels "com.docker.compose.volume"}}' "$vol" 2>/dev/null || true)"

    if [ "$proj_label" != "$COMPOSE_PROJECT_NAME" ]; then
        return 1
    fi
    case "$vol" in
        "${COMPOSE_PROJECT_NAME}_"*) ;;
        *) return 1 ;;
    esac
    case " ${KIQ_EXPECTED_VOLUME_KEYS} " in
        *" ${key_label} "*) return 0 ;;
        *) return 1 ;;
    esac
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
