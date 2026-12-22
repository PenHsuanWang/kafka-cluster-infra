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

# Known service and persistent volume identifiers (mode-aware; default legacy PR01 ZooKeeper)
KIQ_ZK_SERVICES="zookeeper-1 zookeeper-2 zookeeper-3"
KIQ_KRAFT_CONTROLLER_SERVICES=""
KIQ_CONTROL_PLANE_SERVICES="zookeeper-1 zookeeper-2 zookeeper-3"
KIQ_KAFKA_SERVICES="kafka-1 kafka-2 kafka-3"
KIQ_REQUIRED_SERVICES="zookeeper-1 zookeeper-2 zookeeper-3 kafka-1 kafka-2 kafka-3"
KIQ_AUX_SERVICES="kafka-ui jmx-exporter"
KIQ_EXPECTED_VOLUME_KEYS="zookeeper-1-data zookeeper-1-logs zookeeper-2-data zookeeper-2-logs zookeeper-3-data zookeeper-3-logs kafka-1-data kafka-2-data kafka-3-data"
KIQ_FOREIGN_VOLUME_KEYS="kraft-controller-1-metadata kraft-controller-2-metadata kraft-controller-3-metadata kraft-broker-1-data kraft-broker-2-data kraft-broker-3-data"

# Explicit allowlist of supported configuration keys permitted in env files (R02, WP02.3).
# Runtime-control variables (PATH, DOCKER_HOST, DOCKER_CONTEXT, KIQ_*, ALLOW_*,
# CONFIRM_PROJECT, etc.) are intentionally excluded and rejected in env files.
KIQ_SUPPORTED_CONFIG_KEYS="
KAFKA_RUNTIME
ENVIRONMENT
KAFKA_SECURITY_MODE
ENVIRONMENT_FAULT_POLICY
KIQ_PRINCIPALS_POLICY_FILE
KIQ_TLS_CERT_DAYS
KIQ_TLS_MIN_VALID_DAYS
COMPOSE_PROJECT_NAME
KRAFT_COMPOSE_PROJECT_NAME
KAFKA_VERSION
KRAFT_KAFKA_VERSION
KAFKA_UI_IMAGE
KRAFT_KAFKA_UI_IMAGE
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
KRAFT_CONTROLLER_HEAP_SIZE
KRAFT_CONTROLLER_MEMORY_LIMIT
KRAFT_CONTROLLER_CPU_LIMIT
KAFKA_UI_MEMORY_LIMIT
KAFKA_UI_CPU_LIMIT
JMX_EXPORTER_MEMORY_LIMIT
JMX_EXPORTER_CPU_LIMIT
LOG_RETENTION_HOURS
SUBNET
KRAFT_SUBNET
COMPOSE_UP_TIMEOUT_SECONDS
ZK_STARTUP_TIMEOUT_SECONDS
KRAFT_CONTROLLER_STARTUP_TIMEOUT_SECONDS
KAFKA_STARTUP_TIMEOUT_SECONDS
READINESS_PROBE_TIMEOUT_SECONDS
READINESS_POLL_INTERVAL_SECONDS
COMMAND_TIMEOUT_SECONDS
KRAFT_QUORUM_MAX_LAG
KRAFT_QUORUM_MAX_LAG_TIME_MS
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
    _KIQ_LAST_PARSED_KEYS=" "
    while IFS= read -r entry; do
        [ -z "$entry" ] && continue
        key="${entry%%=*}"
        val="${entry#*=}"
        _KIQ_LAST_PARSED_KEYS="${_KIQ_LAST_PARSED_KEYS}${key} "
        if _kiq_is_shell_overridden "$key"; then
            continue
        fi
        printf -v "$key" '%s' "$val"
        export "$key"
    done <<< "$staged_entries"

    return 0
}

# Validate named environment identifier strictly against path traversal (WP03.1, EU03)
kiq_validate_environment_name() {
    local env_name="$1"
    if [ -z "$env_name" ]; then
        return 0
    fi
    case "$env_name" in
        local-dev|integration|resilience-lab|performance)
            return 0
            ;;
        *)
            kiq_log_err "Invalid ENVIRONMENT '${env_name}' (supported values: local-dev, integration, resilience-lab, performance)"
            return 1
            ;;
    esac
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
#
# Mode-aware selection (WP02.3):
#   - KAFKA_RUNTIME defaults to 'zookeeper' (preserves PR01 legacy compatibility)
#   - KAFKA_RUNTIME=kraft selects docker-compose.kraft.yml, KRAFT_KAFKA_VERSION (8.2.5),
#     and distinct default project/subnet unless COMPOSE_PROJECT_NAME/SUBNET was
#     explicitly overridden in shell or ENV_FILE.
kiq_load_runtime_config() {
    KIQ_REPO_ROOT="$(kiq_resolve_repo_root)"
    export KIQ_REPO_ROOT

    local caller_compose_file="${KIQ_COMPOSE_FILE:-}"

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

    # Track keys explicitly provided by caller shell or explicit ENV_FILE (not root .env)
    local explicit_project_override=false
    local explicit_subnet_override=false
    local explicit_runtime_override=false
    if _kiq_is_shell_overridden "COMPOSE_PROJECT_NAME"; then
        explicit_project_override=true
    fi
    if _kiq_is_shell_overridden "SUBNET"; then
        explicit_subnet_override=true
    fi
    if _kiq_is_shell_overridden "KAFKA_RUNTIME"; then
        explicit_runtime_override=true
    fi

    # Track loaded config sources for observability/debugging
    KIQ_CONFIG_SOURCES=""

    # Layer 4 (lowest file layer): repo root .env (if present)
    local default_env="${KIQ_REPO_ROOT}/.env"
    if [ -f "$default_env" ]; then
        kiq_parse_env_file "$default_env" || return 1
        KIQ_CONFIG_SOURCES="${KIQ_CONFIG_SOURCES} ${default_env}"
    fi

    # Layer 3b: named resource profile (PROFILE=local-dev|integration|performance|legacy-8g)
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

    # Layer 3a: named environment purpose (ENVIRONMENT=local-dev|integration|resilience-lab|performance) (WP03.1)
    if [ -n "${ENVIRONMENT:-}" ]; then
        kiq_validate_environment_name "$ENVIRONMENT" || return 1
        local envs_dir="${KIQ_REPO_ROOT}/config/environments"
        local env_preset_file="${envs_dir}/${ENVIRONMENT}.env"
        if [ ! -f "$env_preset_file" ]; then
            kiq_log_err "Environment preset file missing for ENVIRONMENT='${ENVIRONMENT}' (expected ${env_preset_file})"
            return 1
        fi
        local resolved_env_dir resolved_expected_env_dir
        resolved_env_dir="$(cd "$(dirname "$env_preset_file")" && pwd -P)"
        resolved_expected_env_dir="$(cd "$envs_dir" && pwd -P)"
        if [ "$resolved_env_dir" != "$resolved_expected_env_dir" ]; then
            kiq_log_err "Environment path escape rejected for '${ENVIRONMENT}'"
            return 1
        fi
        kiq_parse_env_file "$env_preset_file" || return 1
        KIQ_CONFIG_SOURCES="${KIQ_CONFIG_SOURCES} ${env_preset_file}"
        case "${_KIQ_LAST_PARSED_KEYS:-}" in
            *" COMPOSE_PROJECT_NAME "*) explicit_project_override=true ;;
        esac
        case "${_KIQ_LAST_PARSED_KEYS:-}" in
            *" SUBNET "*) explicit_subnet_override=true ;;
        esac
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
        case "${_KIQ_LAST_PARSED_KEYS:-}" in
            *" COMPOSE_PROJECT_NAME "*) explicit_project_override=true ;;
        esac
        case "${_KIQ_LAST_PARSED_KEYS:-}" in
            *" SUBNET "*) explicit_subnet_override=true ;;
        esac
        case "${_KIQ_LAST_PARSED_KEYS:-}" in
            *" KAFKA_RUNTIME "*) explicit_runtime_override=true ;;
        esac
    fi

    # Layer 5: Built-in safe defaults for anything still unset (never overwrite explicit empty shell values!)
    _kiq_default_if_unset() {
        local var_name="$1"
        local def_val="$2"
        if [ -z "${!var_name+x}" ]; then
            printf -v "$var_name" '%s' "$def_val"
        fi
    }

    _kiq_default_if_unset KAFKA_RUNTIME "zookeeper"
    _kiq_default_if_unset ENVIRONMENT ""
    _kiq_default_if_unset KAFKA_SECURITY_MODE "plaintext"
    _kiq_default_if_unset ENVIRONMENT_FAULT_POLICY "deny"
    _kiq_default_if_unset KIQ_PRINCIPALS_POLICY_FILE "config/security/principals.example.yml"
    _kiq_default_if_unset KIQ_TLS_CERT_DAYS "365"
    _kiq_default_if_unset KIQ_TLS_MIN_VALID_DAYS "14"

    # Named secure environments (integration, resilience-lab, performance) default to modern KRaft
    # ONLY when the operator did not explicitly request KAFKA_RUNTIME in shell or ENV_FILE.
    # Explicit KAFKA_RUNTIME=zookeeper with sasl_ssl is preserved here so kiq_validate_config rejects it fail-closed.
    if [ "$explicit_runtime_override" = "false" ] && [ -n "${ENVIRONMENT:-}" ]; then
        case "$ENVIRONMENT" in
            integration|resilience-lab|performance)
                KAFKA_RUNTIME="kraft"
                ;;
        esac
    fi
    _kiq_default_if_unset COMPOSE_PROJECT_NAME "kafka-prod-cluster"
    _kiq_default_if_unset KRAFT_COMPOSE_PROJECT_NAME "kafka-kraft-cluster"
    _kiq_default_if_unset KAFKA_VERSION "7.5.0"
    _kiq_default_if_unset KRAFT_KAFKA_VERSION "8.2.5"
    _kiq_default_if_unset KAFKA_UI_IMAGE "provectuslabs/kafka-ui:v0.7.2"
    _kiq_default_if_unset KRAFT_KAFKA_UI_IMAGE "kafbat/kafka-ui:v1.5.1"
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
    _kiq_default_if_unset KRAFT_CONTROLLER_HEAP_SIZE "512M"
    _kiq_default_if_unset KRAFT_CONTROLLER_MEMORY_LIMIT "1G"
    _kiq_default_if_unset KRAFT_CONTROLLER_CPU_LIMIT "1.0"
    _kiq_default_if_unset KAFKA_UI_MEMORY_LIMIT "512M"
    _kiq_default_if_unset KAFKA_UI_CPU_LIMIT "0.5"
    _kiq_default_if_unset JMX_EXPORTER_MEMORY_LIMIT "256M"
    _kiq_default_if_unset JMX_EXPORTER_CPU_LIMIT "0.25"

    _kiq_default_if_unset LOG_RETENTION_HOURS "168"
    _kiq_default_if_unset SUBNET "172.25.0.0/16"
    _kiq_default_if_unset KRAFT_SUBNET "172.26.0.0/16"

    _kiq_default_if_unset COMPOSE_UP_TIMEOUT_SECONDS "180"
    _kiq_default_if_unset ZK_STARTUP_TIMEOUT_SECONDS "120"
    _kiq_default_if_unset KRAFT_CONTROLLER_STARTUP_TIMEOUT_SECONDS "120"
    _kiq_default_if_unset KAFKA_STARTUP_TIMEOUT_SECONDS "240"
    _kiq_default_if_unset READINESS_PROBE_TIMEOUT_SECONDS "90"
    _kiq_default_if_unset READINESS_POLL_INTERVAL_SECONDS "2"
    _kiq_default_if_unset COMMAND_TIMEOUT_SECONDS "15"
    _kiq_default_if_unset KRAFT_QUORUM_MAX_LAG "100"
    _kiq_default_if_unset KRAFT_QUORUM_MAX_LAG_TIME_MS "10000"
    _kiq_default_if_unset PREFLIGHT_WARN_DISK_GB "10"
    _kiq_default_if_unset PREFLIGHT_MIN_DISK_GB "2"

    # Validate KAFKA_RUNTIME strictly before resolving Compose file and inventories
    case "${KAFKA_RUNTIME:-}" in
        zookeeper)
            local expected_compose="${KIQ_REPO_ROOT}/docker-compose.yml"
            KIQ_EFFECTIVE_KAFKA_VERSION="$KAFKA_VERSION"
            KIQ_EFFECTIVE_UI_IMAGE="$KAFKA_UI_IMAGE"
            KIQ_ZK_SERVICES="zookeeper-1 zookeeper-2 zookeeper-3"
            KIQ_KRAFT_CONTROLLER_SERVICES=""
            KIQ_CONTROL_PLANE_SERVICES="zookeeper-1 zookeeper-2 zookeeper-3"
            KIQ_KAFKA_SERVICES="kafka-1 kafka-2 kafka-3"
            KIQ_REQUIRED_SERVICES="zookeeper-1 zookeeper-2 zookeeper-3 kafka-1 kafka-2 kafka-3"
            KIQ_AUX_SERVICES="kafka-ui jmx-exporter"
            KIQ_EXPECTED_VOLUME_KEYS="zookeeper-1-data zookeeper-1-logs zookeeper-2-data zookeeper-2-logs zookeeper-3-data zookeeper-3-logs kafka-1-data kafka-2-data kafka-3-data"
            KIQ_FOREIGN_VOLUME_KEYS="kraft-controller-1-metadata kraft-controller-2-metadata kraft-controller-3-metadata kraft-broker-1-data kraft-broker-2-data kraft-broker-3-data"
            ;;
        kraft)
            local expected_compose="${KIQ_REPO_ROOT}/docker-compose.kraft.yml"
            # Distinct default project identity & subnet for KRaft unless explicitly overridden
            if [ "$explicit_project_override" = "false" ]; then
                COMPOSE_PROJECT_NAME="$KRAFT_COMPOSE_PROJECT_NAME"
            fi
            if [ "$explicit_subnet_override" = "false" ]; then
                SUBNET="$KRAFT_SUBNET"
            fi
            KIQ_EFFECTIVE_KAFKA_VERSION="$KRAFT_KAFKA_VERSION"
            KIQ_EFFECTIVE_UI_IMAGE="$KRAFT_KAFKA_UI_IMAGE"
            KIQ_ZK_SERVICES=""
            KIQ_KRAFT_CONTROLLER_SERVICES="kafka-controller-1 kafka-controller-2 kafka-controller-3"
            KIQ_CONTROL_PLANE_SERVICES="kafka-controller-1 kafka-controller-2 kafka-controller-3"
            KIQ_KAFKA_SERVICES="kafka-1 kafka-2 kafka-3"
            KIQ_REQUIRED_SERVICES="kafka-controller-1 kafka-controller-2 kafka-controller-3 kafka-1 kafka-2 kafka-3"
            KIQ_AUX_SERVICES="kafka-ui jmx-exporter"
            KIQ_EXPECTED_VOLUME_KEYS="kraft-controller-1-metadata kraft-controller-2-metadata kraft-controller-3-metadata kraft-broker-1-data kraft-broker-2-data kraft-broker-3-data"
            KIQ_FOREIGN_VOLUME_KEYS="zookeeper-1-data zookeeper-1-logs zookeeper-2-data zookeeper-2-logs zookeeper-3-data zookeeper-3-logs kafka-1-data kafka-2-data kafka-3-data"
            ;;
        *)
            kiq_log_err "Invalid KAFKA_RUNTIME='${KAFKA_RUNTIME:-}' (supported values: zookeeper, kraft)"
            return 1
            ;;
    esac

    # Detect conflicting or unsupported explicit KIQ_COMPOSE_FILE overrides (WP02.3 / KU04)
    if [ -n "$caller_compose_file" ]; then
        local resolved_caller_cf="$caller_compose_file"
        if [ -f "$caller_compose_file" ]; then
            resolved_caller_cf="$(cd "$(dirname "$caller_compose_file")" && pwd -P)/$(basename "$caller_compose_file")"
        elif [ -f "${KIQ_REPO_ROOT}/${caller_compose_file}" ]; then
            resolved_caller_cf="$(cd "$(dirname "${KIQ_REPO_ROOT}/${caller_compose_file}")" && pwd -P)/$(basename "$caller_compose_file")"
        fi
        local resolved_expected_cf
        resolved_expected_cf="$(cd "$(dirname "$expected_compose")" && pwd -P)/$(basename "$expected_compose")"
        if [ "$resolved_caller_cf" != "$resolved_expected_cf" ]; then
            kiq_log_err "Conflicting or unsupported KIQ_COMPOSE_FILE='${caller_compose_file}' for KAFKA_RUNTIME='${KAFKA_RUNTIME}' (expected '${expected_compose}'). Select runtime mode via KAFKA_RUNTIME=zookeeper|kraft."
            return 1
        fi
    fi

    KIQ_COMPOSE_FILE="$expected_compose"
    KIQ_SECURITY_COMPOSE_FILE=""
    if [ "${KAFKA_RUNTIME:-zookeeper}" = "kraft" ] && [ "${KAFKA_SECURITY_MODE:-plaintext}" = "sasl_ssl" ]; then
        KIQ_SECURITY_COMPOSE_FILE="${KIQ_REPO_ROOT}/docker-compose.kraft.security.yml"
        if [ -z "${KIQ_ENV_SECRETS_DIR:-}" ]; then
            local state_root="${KIQ_STATE_DIR:-${HOME}/.kiq}"
            KIQ_ENV_SECRETS_DIR="${state_root}/secrets/pending/${COMPOSE_PROJECT_NAME}"
        fi
    fi
    export KIQ_COMPOSE_FILE KIQ_SECURITY_COMPOSE_FILE KIQ_ENV_SECRETS_DIR
    export KIQ_EFFECTIVE_KAFKA_VERSION KIQ_EFFECTIVE_UI_IMAGE
    export KIQ_ZK_SERVICES KIQ_KRAFT_CONTROLLER_SERVICES KIQ_CONTROL_PLANE_SERVICES
    export KIQ_KAFKA_SERVICES KIQ_REQUIRED_SERVICES KIQ_AUX_SERVICES
    export KIQ_EXPECTED_VOLUME_KEYS KIQ_FOREIGN_VOLUME_KEYS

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

# Validate configuration contract and cross-parameter relationships (mode-aware)
kiq_validate_config() {
    local errors=0

    case "${KAFKA_RUNTIME:-}" in
        zookeeper|kraft) ;;
        *)
            kiq_log_err "Invalid KAFKA_RUNTIME='${KAFKA_RUNTIME:-}' (supported: zookeeper, kraft)"
            errors=$((errors + 1))
            ;;
    esac

    # Validate environment purpose, security mode, and fault policy axes (WP03.1, EU03, EU04, EC16)
    if ! kiq_validate_environment_name "${ENVIRONMENT:-}"; then
        errors=$((errors + 1))
    fi
    case "${KAFKA_SECURITY_MODE:-}" in
        plaintext|sasl_ssl) ;;
        *)
            kiq_log_err "Invalid KAFKA_SECURITY_MODE='${KAFKA_SECURITY_MODE:-}' (supported: plaintext, sasl_ssl)"
            errors=$((errors + 1))
            ;;
    esac
    case "${ENVIRONMENT_FAULT_POLICY:-}" in
        deny|allow_authorized) ;;
        *)
            kiq_log_err "Invalid ENVIRONMENT_FAULT_POLICY='${ENVIRONMENT_FAULT_POLICY:-}' (supported: deny, allow_authorized)"
            errors=$((errors + 1))
            ;;
    esac
    if [ "${ENVIRONMENT_FAULT_POLICY:-deny}" = "allow_authorized" ] && [ "${ENVIRONMENT:-}" != "resilience-lab" ]; then
        kiq_log_err "Invalid policy combination: ENVIRONMENT_FAULT_POLICY='allow_authorized' is permitted ONLY when ENVIRONMENT='resilience-lab' (got ENVIRONMENT='${ENVIRONMENT:-unset}')"
        errors=$((errors + 1))
    fi
    if [ "${KAFKA_RUNTIME:-zookeeper}" = "zookeeper" ] && [ "${KAFKA_SECURITY_MODE:-plaintext}" = "sasl_ssl" ]; then
        kiq_log_err "Unsupported combination: KAFKA_RUNTIME='zookeeper' does not support KAFKA_SECURITY_MODE='sasl_ssl' (legacy mode will NOT silently downgrade to PLAINTEXT; use KAFKA_RUNTIME=kraft)"
        errors=$((errors + 1))
    fi
    if [ -n "${KIQ_SECURITY_COMPOSE_FILE:-}" ] && [ ! -f "$KIQ_SECURITY_COMPOSE_FILE" ]; then
        kiq_log_err "Security Compose override file not found: ${KIQ_SECURITY_COMPOSE_FILE}"
        errors=$((errors + 1))
    fi
    if ! [[ "${KIQ_TLS_CERT_DAYS:-365}" =~ ^[0-9]+$ ]] || [ "${KIQ_TLS_CERT_DAYS:-365}" -lt 1 ]; then
        kiq_log_err "Invalid KIQ_TLS_CERT_DAYS='${KIQ_TLS_CERT_DAYS:-}' (expected positive integer)"
        errors=$((errors + 1))
    fi
    if ! [[ "${KIQ_TLS_MIN_VALID_DAYS:-14}" =~ ^[0-9]+$ ]]; then
        kiq_log_err "Invalid KIQ_TLS_MIN_VALID_DAYS='${KIQ_TLS_MIN_VALID_DAYS:-}' (expected non-negative integer)"
        errors=$((errors + 1))
    fi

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

    # Mode-specific qualified Kafka baseline version check (WP02.1, WP02.3, KU05)
    if [ "${KAFKA_RUNTIME:-zookeeper}" = "zookeeper" ]; then
        if [ -z "${KAFKA_VERSION:-}" ]; then
            kiq_log_err "KAFKA_VERSION must not be empty"
            errors=$((errors + 1))
        elif [ "$KAFKA_VERSION" = "latest" ]; then
            kiq_log_err "KAFKA_VERSION must not be 'latest'"
            errors=$((errors + 1))
        elif [ "$KAFKA_VERSION" != "7.5.0" ] && [ "${ALLOW_UNQUALIFIED_KAFKA_VERSION:-false}" != "true" ]; then
            kiq_log_err "KAFKA_VERSION='${KAFKA_VERSION}' is not the KIQ-PR01 qualified ZooKeeper baseline (7.5.0). Set ALLOW_UNQUALIFIED_KAFKA_VERSION=true only for explicit experimentation."
            errors=$((errors + 1))
        fi
    else
        if [ -z "${KRAFT_KAFKA_VERSION:-}" ]; then
            kiq_log_err "KRAFT_KAFKA_VERSION must not be empty"
            errors=$((errors + 1))
        elif [ "$KRAFT_KAFKA_VERSION" = "latest" ]; then
            kiq_log_err "KRAFT_KAFKA_VERSION must not be 'latest'"
            errors=$((errors + 1))
        elif [ "$KRAFT_KAFKA_VERSION" = "7.5.0" ]; then
            kiq_log_err "KRAFT_KAFKA_VERSION='7.5.0' is disallowed in KRaft mode (legacy PR01 image; qualified KRaft baseline is 8.2.5)"
            errors=$((errors + 1))
        elif [ "$KRAFT_KAFKA_VERSION" != "8.2.5" ] && [ "${ALLOW_UNQUALIFIED_KAFKA_VERSION:-false}" != "true" ]; then
            kiq_log_err "KRAFT_KAFKA_VERSION='${KRAFT_KAFKA_VERSION}' is not the KIQ-PR02 qualified KRaft baseline (8.2.5). Set ALLOW_UNQUALIFIED_KAFKA_VERSION=true only for explicit experimentation."
            errors=$((errors + 1))
        fi
        # Reject hard-coded example Cluster ID or malformed explicit KRAFT_CLUSTER_ID if provided
        if [ -n "${KRAFT_CLUSTER_ID:-}" ]; then
            if [ "$KRAFT_CLUSTER_ID" = "MkU3OEVBNTcwNTJENDM2Qk" ]; then
                kiq_log_err "KRAFT_CLUSTER_ID uses the banned hard-coded example Cluster ID; remove it to allow safe persistent identity initialization"
                errors=$((errors + 1))
            elif ! [[ "$KRAFT_CLUSTER_ID" =~ ^[A-Za-z0-9_-]{22}$ ]]; then
                kiq_log_err "KRAFT_CLUSTER_ID='${KRAFT_CLUSTER_ID}' is invalid (expected 22-character base64url Kafka UUID)"
                errors=$((errors + 1))
            fi
        fi
    fi

    # Auxiliary images must be pinned (not floating :latest)
    local img_var img_val aux_img_vars="KAFKA_UI_IMAGE JMX_EXPORTER_IMAGE"
    if [ "${KAFKA_RUNTIME:-zookeeper}" = "kraft" ]; then
        aux_img_vars="KRAFT_KAFKA_UI_IMAGE JMX_EXPORTER_IMAGE"
    fi
    for img_var in $aux_img_vars; do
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

    # Port validations & duplicate host port detection (mode-specific published ports)
    local p_var p_val seen_ports=" " port_vars
    if [ "${KAFKA_RUNTIME:-zookeeper}" = "kraft" ]; then
        port_vars="EXTERNAL_KAFKA_1_PORT EXTERNAL_KAFKA_2_PORT EXTERNAL_KAFKA_3_PORT KAFKA_1_JMX_HOST_PORT KAFKA_2_JMX_HOST_PORT KAFKA_3_JMX_HOST_PORT KAFKA_UI_HOST_PORT JMX_EXPORTER_HOST_PORT"
    else
        port_vars="EXTERNAL_KAFKA_1_PORT EXTERNAL_KAFKA_2_PORT EXTERNAL_KAFKA_3_PORT ZK_1_HOST_PORT ZK_2_HOST_PORT ZK_3_HOST_PORT KAFKA_1_JMX_HOST_PORT KAFKA_2_JMX_HOST_PORT KAFKA_3_JMX_HOST_PORT KAFKA_UI_HOST_PORT JMX_EXPORTER_HOST_PORT"
    fi
    for p_var in $port_vars; do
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
    local kafka_heap_mib="" kafka_mem_mib="" zk_heap_mib="" zk_mem_mib="" ctrl_heap_mib="" ctrl_mem_mib="" ui_mem_mib="" jmx_mem_mib=""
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

    if [ "${KAFKA_RUNTIME:-zookeeper}" = "zookeeper" ]; then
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
    else
        if ! ctrl_heap_mib="$(kiq_size_to_mib "${KRAFT_CONTROLLER_HEAP_SIZE:-}")" || [ "$ctrl_heap_mib" -lt 256 ]; then
            kiq_log_err "KRAFT_CONTROLLER_HEAP_SIZE='${KRAFT_CONTROLLER_HEAP_SIZE:-}' must be a valid size >= 256M (e.g. 512M, 1G, 2G)"
            errors=$((errors + 1))
        fi
        if ! ctrl_mem_mib="$(kiq_size_to_mib "${KRAFT_CONTROLLER_MEMORY_LIMIT:-}")"; then
            kiq_log_err "KRAFT_CONTROLLER_MEMORY_LIMIT='${KRAFT_CONTROLLER_MEMORY_LIMIT:-}' must be a valid size (e.g. 1G, 2G, 4G)"
            errors=$((errors + 1))
        fi
        if [ -n "$ctrl_heap_mib" ] && [ -n "$ctrl_mem_mib" ]; then
            local min_ctrl_mem=$((ctrl_heap_mib + 256))
            if [ "$ctrl_mem_mib" -lt "$min_ctrl_mem" ]; then
                kiq_log_err "Invalid resource relationship: KRAFT_CONTROLLER_MEMORY_LIMIT (${KRAFT_CONTROLLER_MEMORY_LIMIT} = ${ctrl_mem_mib}MiB) must exceed KRAFT_CONTROLLER_HEAP_SIZE (${KRAFT_CONTROLLER_HEAP_SIZE} = ${ctrl_heap_mib}MiB) by at least 256MiB for JVM native/off-heap overhead"
                errors=$((errors + 1))
            fi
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
    local c_var c_val cpu_vars="KAFKA_CPU_LIMIT ZK_CPU_LIMIT KAFKA_UI_CPU_LIMIT JMX_EXPORTER_CPU_LIMIT"
    if [ "${KAFKA_RUNTIME:-zookeeper}" = "kraft" ]; then
        cpu_vars="KAFKA_CPU_LIMIT KRAFT_CONTROLLER_CPU_LIMIT KAFKA_UI_CPU_LIMIT JMX_EXPORTER_CPU_LIMIT"
    fi
    for c_var in $cpu_vars; do
        c_val="${!c_var:-}"
        if ! kiq_is_positive_decimal "$c_val"; then
            kiq_log_err "${c_var}='${c_val}' must be a positive number"
            errors=$((errors + 1))
        fi
    done

    # Timeout & preflight integer validations
    local t_var t_val timeout_vars="COMPOSE_UP_TIMEOUT_SECONDS ZK_STARTUP_TIMEOUT_SECONDS KAFKA_STARTUP_TIMEOUT_SECONDS READINESS_PROBE_TIMEOUT_SECONDS READINESS_POLL_INTERVAL_SECONDS COMMAND_TIMEOUT_SECONDS PREFLIGHT_WARN_DISK_GB PREFLIGHT_MIN_DISK_GB"
    if [ "${KAFKA_RUNTIME:-zookeeper}" = "kraft" ]; then
        timeout_vars="COMPOSE_UP_TIMEOUT_SECONDS KRAFT_CONTROLLER_STARTUP_TIMEOUT_SECONDS KAFKA_STARTUP_TIMEOUT_SECONDS READINESS_PROBE_TIMEOUT_SECONDS READINESS_POLL_INTERVAL_SECONDS COMMAND_TIMEOUT_SECONDS PREFLIGHT_WARN_DISK_GB PREFLIGHT_MIN_DISK_GB"
        if ! [[ "${KRAFT_QUORUM_MAX_LAG:-}" =~ ^[0-9]+$ ]]; then
            kiq_log_err "KRAFT_QUORUM_MAX_LAG='${KRAFT_QUORUM_MAX_LAG:-}' must be a non-negative integer"
            errors=$((errors + 1))
        fi
        if ! [[ "${KRAFT_QUORUM_MAX_LAG_TIME_MS:-}" =~ ^[0-9]+$ ]] || [ "${KRAFT_QUORUM_MAX_LAG_TIME_MS:-0}" -lt 1000 ]; then
            kiq_log_err "KRAFT_QUORUM_MAX_LAG_TIME_MS='${KRAFT_QUORUM_MAX_LAG_TIME_MS:-}' must be an integer >= 1000"
            errors=$((errors + 1))
        fi
    fi
    for t_var in $timeout_vars; do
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

    local -a file_args=("-f" "$KIQ_COMPOSE_FILE")
    if [ -n "${KIQ_SECURITY_COMPOSE_FILE:-}" ]; then
        file_args+=("-f" "$KIQ_SECURITY_COMPOSE_FILE")
    fi

    if [ "$KIQ_COMPOSE_MODE" = "plugin" ]; then
        kiq_docker compose \
            "${file_args[@]}" \
            --project-directory "$KIQ_REPO_ROOT" \
            -p "$COMPOSE_PROJECT_NAME" \
            "$@"
    else
        if [ -n "${KIQ_LEGACY_DOCKER_HOST:-}" ]; then
            DOCKER_HOST="$KIQ_LEGACY_DOCKER_HOST" DOCKER_CONTEXT="$DOCKER_CONTEXT" \
                "$KIQ_LEGACY_COMPOSE_BIN" \
                "${file_args[@]}" \
                --project-directory "$KIQ_REPO_ROOT" \
                -p "$COMPOSE_PROJECT_NAME" \
                "$@"
        else
            "$KIQ_LEGACY_COMPOSE_BIN" \
                "${file_args[@]}" \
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

    local -a file_args=("-f" "$KIQ_COMPOSE_FILE")
    if [ -n "${KIQ_SECURITY_COMPOSE_FILE:-}" ]; then
        file_args+=("-f" "$KIQ_SECURITY_COMPOSE_FILE")
    fi

    if [ "$KIQ_COMPOSE_MODE" = "plugin" ]; then
        kiq_docker_timeout "$timeout_sec" compose \
            "${file_args[@]}" \
            --project-directory "$KIQ_REPO_ROOT" \
            -p "$COMPOSE_PROJECT_NAME" \
            "$@"
    else
        if [ -n "${KIQ_LEGACY_DOCKER_HOST:-}" ]; then
            DOCKER_HOST="$KIQ_LEGACY_DOCKER_HOST" DOCKER_CONTEXT="$DOCKER_CONTEXT" \
                kiq_run_with_timeout "$timeout_sec" "$KIQ_LEGACY_COMPOSE_BIN" \
                "${file_args[@]}" \
                --project-directory "$KIQ_REPO_ROOT" \
                -p "$COMPOSE_PROJECT_NAME" \
                "$@"
        else
            kiq_run_with_timeout "$timeout_sec" "$KIQ_LEGACY_COMPOSE_BIN" \
                "${file_args[@]}" \
                --project-directory "$KIQ_REPO_ROOT" \
                -p "$COMPOSE_PROJECT_NAME" \
                "$@"
        fi
    fi
}

# Compute sanitized persistent identity record path for a daemon + project (WP02.4)
kiq_kraft_identity_dir() {
    local daemon_id="$1"
    local base_dir="${KIQ_STATE_DIR:-${HOME:-/tmp}/.kiq}/identities"
    local safe_daemon
    safe_daemon="$(printf "%s" "$daemon_id" | tr -cd 'A-Za-z0-9._-')"
    [ -z "$safe_daemon" ] && safe_daemon="unknown-daemon"
    printf "%s/%s\n" "$base_dir" "$safe_daemon"
}

kiq_kraft_identity_file() {
    local daemon_id="$1"
    local project="$2"
    printf "%s/%s.json\n" "$(kiq_kraft_identity_dir "$daemon_id")" "$project"
}

# Verify that project identity is unambiguous and does not collide with another working dir
# or the opposite runtime mode (R03, R12, WP02.3, WP02.9).
# Usage: kiq_verify_project_identity [strict]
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
            --format '{{.ID}}|{{.Label "com.docker.compose.project.working_dir"}}|{{.Label "com.docker.compose.service"}}|{{.Label "com.kiq.runtime"}}|{{.Label "com.docker.compose.project.config_files"}}' 2>/dev/null)"; then
        kiq_log_err "Failed to query Docker daemon for project '${COMPOSE_PROJECT_NAME}' ownership"
        return 1
    fi

    KIQ_VERIFIED_PROJECT_CONTAINERS=0
    local row cid dir_line svc_label rt_label cfg_label
    while IFS= read -r row; do
        [ -z "$row" ] && continue
        cid=""; dir_line=""; svc_label=""; rt_label=""; cfg_label=""
        IFS='|' read -r cid dir_line svc_label rt_label cfg_label <<< "$row"
        # Backward compatibility for mocks that emit only a working_dir string without '|'
        if [ "$row" = "$cid" ]; then
            dir_line="$row"
            cid="unknown"
        fi
        # Cross-mode container guard (WP02.3, WP02.9, KU07)
        if [ -n "$rt_label" ] && [ "$rt_label" != "${KAFKA_RUNTIME:-zookeeper}" ]; then
            kiq_log_err "Cross-mode conflict: project '${COMPOSE_PROJECT_NAME}' has container '${cid}' belonging to runtime '${rt_label}', not '${KAFKA_RUNTIME:-zookeeper}'"
            return 1
        fi
        if [ "${KAFKA_RUNTIME:-zookeeper}" = "kraft" ]; then
            case "$svc_label" in
                zookeeper-*)
                    kiq_log_err "Cross-mode conflict: KRaft operation refused because project '${COMPOSE_PROJECT_NAME}' contains legacy ZooKeeper service '${svc_label}' (${cid})"
                    return 1
                    ;;
            esac
            if [ -n "$cfg_label" ] && [[ "$cfg_label" == *"docker-compose.yml"* ]] && [[ "$cfg_label" != *"docker-compose.kraft.yml"* ]]; then
                kiq_log_err "Cross-mode conflict: KRaft operation refused because project '${COMPOSE_PROJECT_NAME}' container '${cid}' uses legacy Compose file '${cfg_label}'"
                return 1
            fi
        else
            case "$svc_label" in
                kafka-controller-*)
                    kiq_log_err "Cross-mode conflict: ZooKeeper operation refused because project '${COMPOSE_PROJECT_NAME}' contains KRaft controller service '${svc_label}' (${cid})"
                    return 1
                    ;;
            esac
            if [ -n "$cfg_label" ] && [[ "$cfg_label" == *"docker-compose.kraft.yml"* ]]; then
                kiq_log_err "Cross-mode conflict: ZooKeeper operation refused because project '${COMPOSE_PROJECT_NAME}' container '${cid}' uses KRaft Compose file '${cfg_label}'"
                return 1
            fi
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

    # Cross-mode persistent volume guard (detects collisions even after `down` removed containers) (WP02.3, KU08, R03)
    # Fail closed on volume enumeration errors in BOTH standard and strict modes.
    local all_vols=""
    if ! all_vols="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" volume ls --format '{{.Name}}' 2>/dev/null)"; then
        kiq_log_err "Ownership check aborted (fail-closed): failed to list Docker volumes for cross-mode verification"
        return 1
    fi
    local fkey fvol
    for fkey in ${KIQ_FOREIGN_VOLUME_KEYS:-}; do
        fvol="${COMPOSE_PROJECT_NAME}_${fkey}"
        if printf "%s\n" "$all_vols" | awk -v v="$fvol" '$0 == v {found=1; exit} END {exit found ? 0 : 1}'; then
            kiq_log_err "Cross-mode volume collision: project '${COMPOSE_PROJECT_NAME}' has foreign-mode volume '${fvol}' incompatible with KAFKA_RUNTIME='${KAFKA_RUNTIME:-zookeeper}'"
            return 1
        fi
    done

    # Cross-mode persistent KRaft identity record guard (reject legacy ZooKeeper targeting a KRaft project)
    if [ "${KAFKA_RUNTIME:-zookeeper}" = "zookeeper" ]; then
        local cur_did=""
        if cur_did="$(kiq_get_docker_daemon_id 2>/dev/null)"; then
            local kraft_id_file
            kraft_id_file="$(kiq_kraft_identity_file "$cur_did" "$COMPOSE_PROJECT_NAME")"
            if [ -e "$kraft_id_file" ] || [ -L "$kraft_id_file" ]; then
                kiq_log_err "Cross-mode identity conflict: project '${COMPOSE_PROJECT_NAME}' on daemon '${cur_did}' has a persisted KRaft cluster identity (${kraft_id_file}); refusing ZooKeeper operation"
                return 1
            fi
        fi
    fi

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
path, exp_run, exp_proj, exp_root, cur_daemon, exp_runtime = sys.argv[1:7]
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
actual_rt = data.get("runtime_mode")
if actual_rt is not None and actual_rt != exp_runtime:
    print(f"manifest runtime_mode mismatch: manifest={actual_rt} != current={exp_runtime}", file=sys.stderr)
    sys.exit(1)
' "$manifest_path" "$expected_run_id" "$COMPOSE_PROJECT_NAME" "$KIQ_REPO_ROOT" "$current_daemon_id" "${KAFKA_RUNTIME:-zookeeper}"
}

# Authoritative shared run-manifest writer (R10, R11):
# Exclusively creates (O_CREAT|O_EXCL, mode 0600) a daemon-bound, project-bound
# run ownership manifest conforming to kiq_verify_run_manifest(), then immediately
# validates the newly written file with kiq_verify_run_manifest() before returning.
kiq_write_run_manifest() {
    local manifest_path="$1"
    local run_id="$2"
    local project="$3"
    local daemon_id="$4"
    local runtime_mode="${5:-${KAFKA_RUNTIME:-kraft}}"

    if [ -z "$manifest_path" ] || [ -z "$run_id" ] || [ -z "$project" ] || [ -z "$daemon_id" ]; then
        kiq_log_err "kiq_write_run_manifest requires manifest_path, run_id, project, and daemon_id"
        return 1
    fi
    if [ -L "$manifest_path" ] || [ -e "$manifest_path" ]; then
        kiq_log_err "Refusing to overwrite pre-existing run manifest: ${manifest_path}"
        return 1
    fi
    if ! mkdir -p -m 0700 "$(dirname "$manifest_path")" 2>/dev/null; then
        kiq_log_err "Failed to create run manifest directory for '${manifest_path}'"
        return 1
    fi

    if ! python3 -c '
import json, os, sys, time
path, run_id, proj, did, root, rt_mode, pid_s = sys.argv[1:8]
rec = {
    "schema_version": 1,
    "owned_by_current_run": True,
    "run_id": run_id,
    "project": proj,
    "repo_root": root,
    "docker_daemon_id": did,
    "runtime_mode": rt_mode,
    "pid": int(pid_s),
    "created_at_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
}
try:
    fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
except FileExistsError:
    print(f"Run manifest collision (FileExistsError): {path}", file=sys.stderr)
    sys.exit(1)
except OSError as exc:
    print(f"Failed to create run manifest ({path}): {exc}", file=sys.stderr)
    sys.exit(1)
try:
    with os.fdopen(fd, "w") as f:
        json.dump(rec, f, indent=2)
        f.write("\n")
        f.flush()
        os.fsync(f.fileno())
except OSError as exc:
    try:
        os.unlink(path)
    except OSError:
        pass
    print(f"Failed to write run manifest ({path}): {exc}", file=sys.stderr)
    sys.exit(1)
' "$manifest_path" "$run_id" "$project" "$daemon_id" "$KIQ_REPO_ROOT" "$runtime_mode" "$$"; then
        return 1
    fi

    # Immediately validate newly written manifest through the authoritative verifier (R10)
    if ! COMPOSE_PROJECT_NAME="$project" KAFKA_RUNTIME="$runtime_mode" \
        kiq_verify_run_manifest "$manifest_path" "$run_id"; then
        kiq_log_err "Newly written run manifest failed kiq_verify_run_manifest validation: ${manifest_path}"
        rm -f "$manifest_path" 2>/dev/null || true
        return 1
    fi
    return 0
}

# Remove a run manifest ONLY after verifying current-run identity & daemon binding (R11).
# Never removes a pre-existing, foreign, symlinked, or ambiguously owned manifest,
# and explicitly propagates removal failures.
kiq_remove_owned_run_manifest() {
    local manifest_path="$1"
    local expected_run_id="$2"
    local project="$3"
    local runtime_mode="${4:-${KAFKA_RUNTIME:-kraft}}"

    if [ -z "$manifest_path" ] || [ -z "$expected_run_id" ] || [ -z "$project" ]; then
        kiq_log_err "kiq_remove_owned_run_manifest requires manifest_path, expected_run_id, and project"
        return 1
    fi
    if [ ! -e "$manifest_path" ] && [ ! -L "$manifest_path" ]; then
        return 0
    fi
    if [ -L "$manifest_path" ] || [ ! -f "$manifest_path" ]; then
        kiq_log_err "Refusing to remove non-regular or symlinked run manifest: ${manifest_path}"
        return 1
    fi
    if ! COMPOSE_PROJECT_NAME="$project" KAFKA_RUNTIME="$runtime_mode" \
        kiq_verify_run_manifest "$manifest_path" "$expected_run_id"; then
        kiq_log_err "Refusing to remove unverified or foreign run manifest: ${manifest_path}"
        return 1
    fi
    if ! rm -f "$manifest_path" 2>/dev/null || [ -e "$manifest_path" ] || [ -L "$manifest_path" ]; then
        kiq_log_err "Failed to remove owned run manifest '${manifest_path}' (residual manifest remains)"
        return 1
    fi
    return 0
}

# Verify a single volume is strictly owned by this project and runtime mode (R03, WP02.9)
kiq_is_owned_volume() {
    local vol="$1"
    local inspect_out proj_label key_label workdir_label rt_label

    if ! inspect_out="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" volume inspect \
        -f '{{index .Labels "com.docker.compose.project"}}|{{index .Labels "com.docker.compose.volume"}}|{{index .Labels "com.docker.compose.project.working_dir"}}|{{index .Labels "com.kiq.runtime"}}' \
        "$vol" 2>/dev/null)"; then
        return 1
    fi

    proj_label=""; key_label=""; workdir_label=""; rt_label=""
    IFS='|' read -r proj_label key_label workdir_label rt_label <<< "$inspect_out"

    # Must carry exact project label
    if [ "$proj_label" != "$COMPOSE_PROJECT_NAME" ]; then
        return 1
    fi
    # Must match expected volume key for the active runtime mode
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
    # If runtime label exists on volume, it must match active KAFKA_RUNTIME
    if [ -n "$rt_label" ] && [ "$rt_label" != "${KAFKA_RUNTIME:-zookeeper}" ]; then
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
    printf "Runtime Mode:    %s\n" "${KAFKA_RUNTIME:-zookeeper}"
    printf "Environment:     %s (fault_policy: %s)\n" "${ENVIRONMENT:-default}" "${ENVIRONMENT_FAULT_POLICY:-deny}"
    printf "Security Mode:   %s\n" "${KAFKA_SECURITY_MODE:-plaintext}"
    printf "Project:         %s\n" "$COMPOSE_PROJECT_NAME"
    printf "Repo Root:       %s\n" "$KIQ_REPO_ROOT"
    printf "Compose File:    %s\n" "$KIQ_COMPOSE_FILE"
    if [ -n "${KIQ_SECURITY_COMPOSE_FILE:-}" ]; then
        printf "Security File:   %s\n" "$KIQ_SECURITY_COMPOSE_FILE"
    fi
    printf "Compose CLI:     %s (%s)\n" "${KIQ_COMPOSE_MODE:-uninitialized}" "${KIQ_COMPOSE_VERSION:-unknown}"
    printf "Docker Context:  %s\n" "${DOCKER_CONTEXT:-$(kiq_docker context show 2>/dev/null || echo 'unknown')}"
    if [ "${KAFKA_RUNTIME:-zookeeper}" = "kraft" ]; then
        printf "Kafka Baseline:  %s (KRaft; profile: %s, broker heap/mem: %s/%s, controller heap/mem: %s/%s)\n" \
            "$KIQ_EFFECTIVE_KAFKA_VERSION" "$RESOURCE_PROFILE" \
            "$KAFKA_HEAP_SIZE" "$KAFKA_MEMORY_LIMIT" \
            "$KRAFT_CONTROLLER_HEAP_SIZE" "$KRAFT_CONTROLLER_MEMORY_LIMIT"
        if [ -n "${KRAFT_CLUSTER_ID:-}" ]; then
            printf "Cluster ID:      %s\n" "$KRAFT_CLUSTER_ID"
        fi
    else
        printf "Kafka Baseline:  %s (ZooKeeper; profile: %s, heap: %s, limit: %s)\n" \
            "$KIQ_EFFECTIVE_KAFKA_VERSION" "$RESOURCE_PROFILE" "$KAFKA_HEAP_SIZE" "$KAFKA_MEMORY_LIMIT"
    fi
    printf "External Hosts:  %s:%s, %s:%s, %s:%s (bind: %s)\n" \
        "$EXTERNAL_KAFKA_1_HOST" "$EXTERNAL_KAFKA_1_PORT" \
        "$EXTERNAL_KAFKA_2_HOST" "$EXTERNAL_KAFKA_2_PORT" \
        "$EXTERNAL_KAFKA_3_HOST" "$EXTERNAL_KAFKA_3_PORT" \
        "$KAFKA_EXTERNAL_BIND_ADDRESS"
}
