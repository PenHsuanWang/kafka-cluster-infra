#!/usr/bin/env bash
# ==============================================================================
# KIQ-PR01 Resource, Configuration & Storage Preflight Check
#
# Severity levels:
#   PASS    - Check verified and satisfied
#   WARNING - Startup may proceed with documented risk
#   UNKNOWN - Authoritative data could not be determined (never fabricated)
#   FATAL   - Startup MUST NOT proceed (fail-closed)
#
# Exit codes:
#   0 - No FATAL findings (startup allowed)
#   1 - One or more FATAL findings (startup blocked)
#   2 - Script usage or internal execution error
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/runtime.sh
. "${SCRIPT_DIR}/lib/runtime.sh"

OUTPUT_JSON=false
for arg in "$@"; do
    case "$arg" in
        --json) OUTPUT_JSON=true ;;
        -h|--help)
            cat <<'EOF'
Usage: scripts/preflight.sh [--json]

Runs configuration, Docker daemon, Compose, architecture, memory, Docker storage,
image availability, host port ownership, and network subnet preflight checks.

Environment overrides:
  PROFILE=local-dev|integration|performance|legacy-8g
  ENV_FILE=/path/to/env
  COMPOSE_PROJECT_NAME=<project>
  PREFLIGHT_STRICT_STORAGE=true|false
  PREFLIGHT_REQUIRE_LOCAL_IMAGES=true|false
EOF
            exit 0
            ;;
        *)
            kiq_log_err "Unknown argument: ${arg}"
            exit 2
            ;;
    esac
done

# Accumulate check results as tab-delimited lines (Bash 3.2 safe, no associative arrays)
CHECKS_LOG=""
PASS_COUNT=0
WARN_COUNT=0
UNKNOWN_COUNT=0
FATAL_COUNT=0

record_check() {
    local id="$1"
    local status="$2"
    local detail="$3"
    # Sanitize tabs/newlines in detail
    detail="$(printf "%s" "$detail" | tr '\t\r\n' '   ')"
    CHECKS_LOG="${CHECKS_LOG}${id}"$'\t'"${status}"$'\t'"${detail}"$'\n'

    case "$status" in
        PASS)    PASS_COUNT=$((PASS_COUNT + 1)) ;;
        WARNING) WARN_COUNT=$((WARN_COUNT + 1)) ;;
        UNKNOWN) UNKNOWN_COUNT=$((UNKNOWN_COUNT + 1)) ;;
        FATAL)   FATAL_COUNT=$((FATAL_COUNT + 1)) ;;
    esac

    if [ "$OUTPUT_JSON" = "false" ]; then
        case "$status" in
            PASS)    printf "%b[PASS]    %s: %s%b\n" "$KIQ_GREEN" "$id" "$detail" "$KIQ_NC" ;;
            WARNING) printf "%b[WARNING] %s: %s%b\n" "$KIQ_YELLOW" "$id" "$detail" "$KIQ_NC" ;;
            UNKNOWN) printf "%b[UNKNOWN] %s: %s%b\n" "$KIQ_YELLOW" "$id" "$detail" "$KIQ_NC" ;;
            FATAL)   printf "%b[FATAL]   %s: %s%b\n" "$KIQ_RED" "$id" "$detail" "$KIQ_NC" ;;
        esac
    fi
}

emit_report_and_exit() {
    local verdict="PASS"
    local exit_code=0
    if [ "$FATAL_COUNT" -gt 0 ]; then
        verdict="FATAL"
        exit_code=1
    elif [ "$UNKNOWN_COUNT" -gt 0 ] && [ "${PREFLIGHT_STRICT_STORAGE:-false}" = "true" ]; then
        verdict="FATAL"
        exit_code=1
    elif [ "$WARN_COUNT" -gt 0 ] || [ "$UNKNOWN_COUNT" -gt 0 ]; then
        verdict="WARNING"
        exit_code=0
    fi

    if [ "$OUTPUT_JSON" = "true" ]; then
        python3 - "$verdict" "$PASS_COUNT" "$WARN_COUNT" "$UNKNOWN_COUNT" "$FATAL_COUNT" \
            "${COMPOSE_PROJECT_NAME:-}" "${RESOURCE_PROFILE:-}" "${KAFKA_VERSION:-}" "$CHECKS_LOG" <<'PYEOF'
import json
import sys

verdict, p, w, u, f, project, profile, version, raw = sys.argv[1:10]
checks = []
for line in raw.splitlines():
    if not line.strip():
        continue
    parts = line.split("\t", 2)
    if len(parts) == 3:
        checks.append({"id": parts[0], "status": parts[1], "detail": parts[2]})

print(json.dumps({
    "verdict": verdict,
    "project": project,
    "profile": profile,
    "kafka_version": version,
    "summary": {
        "pass": int(p),
        "warning": int(w),
        "unknown": int(u),
        "fatal": int(f),
    },
    "checks": checks,
}, indent=2))
PYEOF
    else
        printf "\nPreflight Summary: verdict=%s (pass=%d, warning=%d, unknown=%d, fatal=%d)\n" \
            "$verdict" "$PASS_COUNT" "$WARN_COUNT" "$UNKNOWN_COUNT" "$FATAL_COUNT"
    fi
    exit "$exit_code"
}

if [ "$OUTPUT_JSON" = "false" ]; then
    printf "%b=== KIQ-PR01 Preflight Check ===%b\n" "$KIQ_BLUE" "$KIQ_NC"
fi

# 1. Load & validate configuration contract
cfg_err=""
if ! cfg_err="$(kiq_load_runtime_config 2>&1)"; then
    record_check "config_load" "FATAL" "Failed to load runtime configuration: ${cfg_err}"
    emit_report_and_exit
fi
# Load again in current shell (previous call ran in subshell for error capture)
kiq_load_runtime_config >/dev/null 2>&1

if ! val_err="$(kiq_validate_config 2>&1)"; then
    record_check "config_contract" "FATAL" "Configuration validation failed: ${val_err}"
    emit_report_and_exit
else
    record_check "config_contract" "PASS" "Project=${COMPOSE_PROJECT_NAME}, Profile=${RESOURCE_PROFILE}, Kafka=${KAFKA_VERSION}, Heap=${KAFKA_HEAP_SIZE}, MemLimit=${KAFKA_MEMORY_LIMIT}"
fi

# 2. Docker CLI & Daemon connectivity
if ! command -v "$KIQ_DOCKER_BIN" >/dev/null 2>&1; then
    record_check "docker_cli" "FATAL" "Docker CLI '${KIQ_DOCKER_BIN}' not found in PATH"
    emit_report_and_exit
fi

DOCKER_INFO_RAW=""
if ! DOCKER_INFO_RAW="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" \
    info --format '{{.OSType}}|{{.Architecture}}|{{.NCPU}}|{{.MemTotal}}|{{.DockerRootDir}}|{{.Driver}}|{{.OperatingSystem}}' 2>&1)"; then
    record_check "docker_daemon" "FATAL" "Docker daemon unreachable: ${DOCKER_INFO_RAW}"
    emit_report_and_exit
fi

IFS='|' read -r D_OSTYPE D_ARCH D_NCPU D_MEM_BYTES D_ROOT_DIR D_DRIVER D_OS <<< "$DOCKER_INFO_RAW"
ACTIVE_CONTEXT="${DOCKER_CONTEXT:-$(kiq_docker context show 2>/dev/null || echo 'unknown')}"
record_check "docker_daemon" "PASS" "Connected (context=${ACTIVE_CONTEXT}, os=${D_OS}, arch=${D_ARCH}, cpus=${D_NCPU}, driver=${D_DRIVER})"

# 3. Compose CLI availability
if compose_err="$(kiq_detect_compose_cmd 2>&1)"; then
    kiq_detect_compose_cmd >/dev/null 2>&1
    if [ "$KIQ_COMPOSE_MODE" = "plugin" ]; then
        record_check "compose_cli" "PASS" "Using modern 'docker compose' (${KIQ_COMPOSE_VERSION})"
    else
        record_check "compose_cli" "WARNING" "Using fallback '${KIQ_LEGACY_COMPOSE_BIN}' (${KIQ_COMPOSE_VERSION}); prefer 'docker compose' plugin"
    fi
else
    record_check "compose_cli" "FATAL" "${compose_err}"
    emit_report_and_exit
fi

# 4. Effective Compose config validation
if compose_cfg_err="$(kiq_compose_timeout "$COMMAND_TIMEOUT_SECONDS" config --quiet 2>&1)"; then
    record_check "compose_config" "PASS" "Effective Compose configuration valid (${KIQ_COMPOSE_FILE})"
else
    record_check "compose_config" "FATAL" "Invalid Compose configuration: ${compose_cfg_err}"
    emit_report_and_exit
fi

# 5. Project identity ownership check
if id_err="$(kiq_verify_project_identity 2>&1)"; then
    record_check "project_identity" "PASS" "Project '${COMPOSE_PROJECT_NAME}' ownership verified for ${KIQ_REPO_ROOT}"
else
    record_check "project_identity" "FATAL" "${id_err}"
fi

# 6. CPU architecture compatibility
case "$D_ARCH" in
    x86_64|amd64|aarch64|arm64)
        record_check "cpu_architecture" "PASS" "Docker daemon architecture '${D_ARCH}' is supported by pinned multi-arch images"
        ;;
    *)
        record_check "cpu_architecture" "WARNING" "Unverified Docker daemon architecture '${D_ARCH}'; image compatibility not qualified"
        ;;
esac

# 7. Memory budget vs Docker daemon capacity
kafka_heap_mib="$(kiq_size_to_mib "$KAFKA_HEAP_SIZE")"
kafka_mem_mib="$(kiq_size_to_mib "$KAFKA_MEMORY_LIMIT")"
zk_heap_mib="$(kiq_size_to_mib "$ZK_HEAP_SIZE")"
zk_mem_mib="$(kiq_size_to_mib "$ZK_MEMORY_LIMIT")"
ui_mem_mib="$(kiq_size_to_mib "$KAFKA_UI_MEMORY_LIMIT")"
jmx_mem_mib="$(kiq_size_to_mib "$JMX_EXPORTER_MEMORY_LIMIT")"

total_heap_mib=$(( (kafka_heap_mib * 3) + (zk_heap_mib * 3) ))
total_limits_mib=$(( (kafka_mem_mib * 3) + (zk_mem_mib * 3) + ui_mem_mib + jmx_mem_mib ))

if [[ "${D_MEM_BYTES:-}" =~ ^[0-9]+$ ]] && [ "$D_MEM_BYTES" -gt 0 ]; then
    daemon_mem_mib=$(( D_MEM_BYTES / 1048576 ))
    if [ "$total_heap_mib" -ge "$daemon_mem_mib" ]; then
        record_check "memory_budget" "FATAL" "Requested JVM heap (${total_heap_mib} MiB) meets/exceeds Docker daemon RAM (${daemon_mem_mib} MiB). Select a smaller profile (e.g. PROFILE=local-dev)."
    elif [ "$total_limits_mib" -gt "$daemon_mem_mib" ]; then
        record_check "memory_budget" "WARNING" "Sum of container limits (${total_limits_mib} MiB; JVM heap ${total_heap_mib} MiB) exceeds Docker daemon RAM (${daemon_mem_mib} MiB); page cache / OOM risk under load."
    else
        record_check "memory_budget" "PASS" "Docker daemon RAM=${daemon_mem_mib} MiB; total JVM heap=${total_heap_mib} MiB; total container limits=${total_limits_mib} MiB"
    fi
else
    record_check "memory_budget" "UNKNOWN" "Docker daemon memory capacity could not be determined from 'docker info'"
fi

# 8. Required image availability / pull capability
REQUIRED_IMAGES="confluentinc/cp-zookeeper:${KAFKA_VERSION} confluentinc/cp-kafka:${KAFKA_VERSION} ${KAFKA_UI_IMAGE} ${JMX_EXPORTER_IMAGE}"
MISSING_LOCAL=""
UNPULLABLE=""

for img in $REQUIRED_IMAGES; do
    if ! kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" image inspect "$img" >/dev/null 2>&1; then
        MISSING_LOCAL="${MISSING_LOCAL} ${img}"
        if [ "${PREFLIGHT_REQUIRE_LOCAL_IMAGES:-false}" = "true" ]; then
            UNPULLABLE="${UNPULLABLE} ${img}"
        else
            if ! kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" manifest inspect "$img" >/dev/null 2>&1; then
                UNPULLABLE="${UNPULLABLE} ${img}"
            fi
        fi
    fi
done

if [ -n "$UNPULLABLE" ]; then
    record_check "required_images" "FATAL" "Required image(s) missing locally and not reachable/pullable:${UNPULLABLE}"
elif [ -n "$MISSING_LOCAL" ]; then
    record_check "required_images" "WARNING" "Image(s) not cached locally (verified pullable):${MISSING_LOCAL}"
else
    record_check "required_images" "PASS" "All 4 pinned required images are cached locally"
fi

# 9. Docker storage location and available capacity (never fabricate from client repo df)
HOST_OS="$(uname -s 2>/dev/null || echo 'Unknown')"
STORAGE_MEASURED=false
STORAGE_AVAIL_KB=""
STORAGE_SOURCE=""

# Inspect existing project volumes if any
EXISTING_VOLS="$(kiq_list_owned_volumes 2>/dev/null || true)"
EXISTING_VOL_COUNT=0
if [ -n "$EXISTING_VOLS" ]; then
    EXISTING_VOL_COUNT="$(printf "%s\n" "$EXISTING_VOLS" | awk 'NF{c++} END{print c+0}')"
fi

# Case A: Native local Linux host with direct access to DockerRootDir
IS_DESKTOP_OR_WSL=false
case "${D_OS:-} ${ACTIVE_CONTEXT:-}" in
    *"Docker Desktop"*|*"desktop"*|*"WSL"*|*"wsl"*) IS_DESKTOP_OR_WSL=true ;;
esac

if [ "$HOST_OS" = "Linux" ] && [ "$IS_DESKTOP_OR_WSL" = "false" ] && [ -n "${D_ROOT_DIR:-}" ] && [ -d "$D_ROOT_DIR" ]; then
    if df_line="$(df -Pk "$D_ROOT_DIR" 2>/dev/null | awk 'NR==2 {print $4}')"; then
        if [[ "$df_line" =~ ^[0-9]+$ ]]; then
            STORAGE_AVAIL_KB="$df_line"
            STORAGE_MEASURED=true
            STORAGE_SOURCE="host DockerRootDir (${D_ROOT_DIR})"
        fi
    fi
fi

# Case B: Docker Desktop / WSL2 / remote daemon — probe actual daemon volume filesystem via cached Kafka image
if [ "$STORAGE_MEASURED" = "false" ] && [ "${PREFLIGHT_DISABLE_STORAGE_PROBE:-false}" != "true" ]; then
    if kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" image inspect "confluentinc/cp-kafka:${KAFKA_VERSION}" >/dev/null 2>&1; then
        if df_line="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" \
            run --rm --entrypoint df "confluentinc/cp-kafka:${KAFKA_VERSION}" -Pk /var/lib/kafka/data 2>/dev/null | awk 'NR==2 {print $4}')"; then
            if [[ "$df_line" =~ ^[0-9]+$ ]]; then
                STORAGE_AVAIL_KB="$df_line"
                STORAGE_MEASURED=true
                STORAGE_SOURCE="Docker daemon volume filesystem (${D_OS}, RootDir=${D_ROOT_DIR})"
            fi
        fi
    fi
fi

if [ "$STORAGE_MEASURED" = "true" ]; then
    avail_gb=$(( STORAGE_AVAIL_KB / 1048576 ))
    avail_mb=$(( STORAGE_AVAIL_KB / 1024 ))
    if [ "$avail_gb" -lt "$PREFLIGHT_MIN_DISK_GB" ]; then
        record_check "docker_storage" "FATAL" "Insufficient Docker storage on ${STORAGE_SOURCE}: ${avail_mb} MiB (${avail_gb} GiB) available to broker user (hard floor: ${PREFLIGHT_MIN_DISK_GB} GiB; existing owned volumes: ${EXISTING_VOL_COUNT})"
    elif [ "$avail_gb" -lt "$PREFLIGHT_WARN_DISK_GB" ]; then
        record_check "docker_storage" "WARNING" "Low Docker storage on ${STORAGE_SOURCE}: ${avail_gb} GiB (${avail_mb} MiB) available (recommended >= ${PREFLIGHT_WARN_DISK_GB} GiB; existing owned volumes: ${EXISTING_VOL_COUNT})"
    else
        record_check "docker_storage" "PASS" "Docker storage on ${STORAGE_SOURCE}: ${avail_gb} GiB available (existing owned volumes: ${EXISTING_VOL_COUNT})"
    fi
else
    record_check "docker_storage" "UNKNOWN" "Authoritative Docker daemon volume storage capacity could not be verified for context='${ACTIVE_CONTEXT}' (RootDir=${D_ROOT_DIR}, host OS=${HOST_OS}); refusing to substitute client repository filesystem capacity"
fi

# 10. Host port availability & project ownership check
# Collect ports already published by THIS project (allowed for idempotent start/restart)
PROJECT_PORTS="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" \
    ps --filter "label=com.docker.compose.project=${COMPOSE_PROJECT_NAME}" --format '{{.Ports}}' 2>/dev/null || true)"
ALL_DOCKER_PORTS="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" \
    ps --format '{{.Label "com.docker.compose.project"}}|{{.Names}}|{{.Ports}}' 2>/dev/null || true)"

PORT_CONFLICTS=""
CHECK_PORT_SPECS="
EXTERNAL_KAFKA_1_PORT:${KAFKA_EXTERNAL_BIND_ADDRESS}:${EXTERNAL_KAFKA_1_PORT}
EXTERNAL_KAFKA_2_PORT:${KAFKA_EXTERNAL_BIND_ADDRESS}:${EXTERNAL_KAFKA_2_PORT}
EXTERNAL_KAFKA_3_PORT:${KAFKA_EXTERNAL_BIND_ADDRESS}:${EXTERNAL_KAFKA_3_PORT}
ZK_1_HOST_PORT:${LOCAL_ADMIN_BIND_ADDRESS}:${ZK_1_HOST_PORT}
ZK_2_HOST_PORT:${LOCAL_ADMIN_BIND_ADDRESS}:${ZK_2_HOST_PORT}
ZK_3_HOST_PORT:${LOCAL_ADMIN_BIND_ADDRESS}:${ZK_3_HOST_PORT}
KAFKA_1_JMX_HOST_PORT:${LOCAL_ADMIN_BIND_ADDRESS}:${KAFKA_1_JMX_HOST_PORT}
KAFKA_2_JMX_HOST_PORT:${LOCAL_ADMIN_BIND_ADDRESS}:${KAFKA_2_JMX_HOST_PORT}
KAFKA_3_JMX_HOST_PORT:${LOCAL_ADMIN_BIND_ADDRESS}:${KAFKA_3_JMX_HOST_PORT}
KAFKA_UI_HOST_PORT:${LOCAL_ADMIN_BIND_ADDRESS}:${KAFKA_UI_HOST_PORT}
JMX_EXPORTER_HOST_PORT:${LOCAL_ADMIN_BIND_ADDRESS}:${JMX_EXPORTER_HOST_PORT}
"

for spec in $CHECK_PORT_SPECS; do
    IFS=':' read -r p_name p_bind p_port <<< "$spec"
    # Skip if already owned by THIS Compose project
    if printf "%s\n" "$PROJECT_PORTS" | grep -Eq ":${p_port}->"; then
        continue
    fi
    # Check if owned by another Docker container
    other_owner="$(printf "%s\n" "$ALL_DOCKER_PORTS" | awk -F'|' -v proj="$COMPOSE_PROJECT_NAME" -v port=":${p_port}->" '$1 != proj && index($3, port) > 0 {print $2 " (project=" ($1==""?"none":$1) ")"; exit}')"
    if [ -n "$other_owner" ]; then
        PORT_CONFLICTS="${PORT_CONFLICTS} ${p_name}(${p_port} used by container ${other_owner})"
        continue
    fi
    # Check non-Docker host listeners via python3 bind test on local host (only when using local context)
    if command -v python3 >/dev/null 2>&1 && [ "${PREFLIGHT_SKIP_HOST_PORT_BIND_TEST:-false}" != "true" ]; then
        if ! python3 - "$p_bind" "$p_port" <<'PYEOF'
import socket, sys
bind_addr = sys.argv[1]
port = int(sys.argv[2])
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
try:
    s.bind((bind_addr, port))
except OSError:
    sys.exit(1)
finally:
    s.close()
PYEOF
        then
            PORT_CONFLICTS="${PORT_CONFLICTS} ${p_name}(${p_bind}:${p_port} already in use on host)"
        fi
    fi
done

if [ -n "$PORT_CONFLICTS" ]; then
    record_check "host_ports" "FATAL" "Port conflict(s) detected:${PORT_CONFLICTS}"
else
    record_check "host_ports" "PASS" "All 11 configured host ports are available or owned by project '${COMPOSE_PROJECT_NAME}'"
fi

# 11. Docker network subnet conflict check
NET_NAME="$(kiq_project_network_name)"
NET_CONFLICT=""
NET_IDS="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" network ls --format '{{.Name}}' 2>/dev/null || true)"
while IFS= read -r existing_net; do
    [ -z "$existing_net" ] && continue
    existing_subnet="$(kiq_docker network inspect -f '{{range .IPAM.Config}}{{.Subnet}}{{end}}' "$existing_net" 2>/dev/null || true)"
    [ -z "$existing_subnet" ] && continue
    if [ "$existing_net" = "$NET_NAME" ]; then
        if [ "$existing_subnet" != "$SUBNET" ]; then
            NET_CONFLICT="Existing project network '${NET_NAME}' uses subnet ${existing_subnet}, conflicting with configured SUBNET=${SUBNET}"
            break
        fi
    elif [ "$existing_subnet" = "$SUBNET" ]; then
        NET_CONFLICT="Configured SUBNET=${SUBNET} conflicts with existing unrelated Docker network '${existing_net}'"
        break
    fi
done <<< "$NET_IDS"

if [ -n "$NET_CONFLICT" ]; then
    record_check "docker_network" "FATAL" "${NET_CONFLICT}"
else
    record_check "docker_network" "PASS" "Network '${NET_NAME}' (subnet ${SUBNET}) has no conflicts"
fi

# 12. Security boundary warning for non-loopback PLAINTEXT bindings
if [ "$KAFKA_EXTERNAL_BIND_ADDRESS" != "127.0.0.1" ] || [ "$LOCAL_ADMIN_BIND_ADDRESS" != "127.0.0.1" ]; then
    record_check "security_boundary" "WARNING" "Non-loopback bind configured (external=${KAFKA_EXTERNAL_BIND_ADDRESS}, admin=${LOCAL_ADMIN_BIND_ADDRESS}). PR01 uses unencrypted/unauthenticated PLAINTEXT; restrict to trusted private networks only."
else
    record_check "security_boundary" "PASS" "Conservative loopback bind addresses active (127.0.0.1); PLAINTEXT not exposed externally"
fi

emit_report_and_exit
