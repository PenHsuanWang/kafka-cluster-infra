#!/usr/bin/env bash
# ==============================================================================
# KIQ-PR01 Resource, Configuration & Storage Preflight Check (Hardened — R08)
#
# Severity levels:
#   PASS    - Check verified and satisfied
#   WARNING - Startup may proceed with documented risk
#   UNKNOWN - Authoritative data could not be determined (never fabricated)
#   FATAL   - Startup MUST NOT proceed (fail-closed)
#
# Accuracy guarantees (R08):
#   - Distinguishes local_linux, docker_desktop, wsl2, and remote_daemon contexts
#   - Never uses client filesystem df or client socket.bind() as remote daemon proof
#   - Detects overlapping IPv4 CIDR ranges (not only identical CIDR strings)
#   - Never converts Docker network/port inspection command failures into "no conflict"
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
# shellcheck source=scripts/lib/environment.sh
. "${SCRIPT_DIR}/lib/environment.sh"
# shellcheck source=scripts/lib/security.sh
. "${SCRIPT_DIR}/lib/security.sh"

OUTPUT_JSON=false
CORE_ONLY="${PREFLIGHT_CORE_ONLY:-false}"
for arg in "$@"; do
    case "$arg" in
        --json) OUTPUT_JSON=true ;;
        --core-only) CORE_ONLY=true ;;
        -h|--help)
            cat <<'EOF'
Usage: scripts/preflight.sh [--json] [--core-only]

Runs configuration, Docker daemon, Compose, topology, architecture, memory,
authoritative Docker storage, image availability, host port ownership, and
overlapping CIDR network subnet preflight checks.

Options:
  --json       Emit structured JSON output
  --core-only  Require only core Kafka/control-plane images, ports, and memory
               (optional kafka-ui and jmx-exporter reported as auxiliary warnings)

Environment overrides:
  KAFKA_RUNTIME=zookeeper|kraft
  PROFILE=local-dev|integration|performance|legacy-8g
  ENV_FILE=/path/to/env
  COMPOSE_PROJECT_NAME=<project>
  PREFLIGHT_CORE_ONLY=true|false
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

CHECKS_LOG=""
PASS_COUNT=0
WARN_COUNT=0
UNKNOWN_COUNT=0
MANDATORY_UNKNOWN_COUNT=0
FATAL_COUNT=0
DAEMON_TOPOLOGY="unknown"
ACTIVE_OVERRIDES=""

record_check() {
    local id="$1"
    local status="$2"
    local detail="$3"
    local is_mandatory="${4:-false}"
    detail="$(printf "%s" "$detail" | tr '\t\r\n' '   ')"
    CHECKS_LOG="${CHECKS_LOG}${id}"$'\t'"${status}"$'\t'"${detail}"$'\n'

    case "$status" in
        PASS)    PASS_COUNT=$((PASS_COUNT + 1)) ;;
        WARNING) WARN_COUNT=$((WARN_COUNT + 1)) ;;
        UNKNOWN)
            UNKNOWN_COUNT=$((UNKNOWN_COUNT + 1))
            if [ "$is_mandatory" = "true" ]; then
                MANDATORY_UNKNOWN_COUNT=$((MANDATORY_UNKNOWN_COUNT + 1))
            fi
            ;;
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
    elif [ "$MANDATORY_UNKNOWN_COUNT" -gt 0 ]; then
        verdict="BLOCKED"
        exit_code=1
    elif [ "$WARN_COUNT" -gt 0 ] || [ "$UNKNOWN_COUNT" -gt 0 ]; then
        verdict="WARNING"
        exit_code=0
    fi

    if [ "$OUTPUT_JSON" = "true" ]; then
        python3 -c '
import json, sys
verdict, p, w, u, mu, f, rt_mode, core_only, project, profile, version, topo, overrides_raw, raw = sys.argv[1:15]
checks = []
for line in raw.splitlines():
    if not line.strip():
        continue
    parts = line.split("\t", 2)
    if len(parts) == 3:
        checks.append({"id": parts[0], "status": parts[1], "detail": parts[2]})

print(json.dumps({
    "verdict": verdict,
    "runtime_mode": rt_mode,
    "core_only": core_only == "true",
    "project": project,
    "profile": profile,
    "kafka_version": version,
    "daemon_topology": topo,
    "overrides": [x for x in overrides_raw.split() if x],
    "summary": {
        "pass": int(p),
        "warning": int(w),
        "unknown": int(u),
        "mandatory_unknown": int(mu),
        "fatal": int(f),
    },
    "checks": checks,
}, indent=2))
' "$verdict" "$PASS_COUNT" "$WARN_COUNT" "$UNKNOWN_COUNT" "$MANDATORY_UNKNOWN_COUNT" "$FATAL_COUNT" \
  "${KAFKA_RUNTIME:-zookeeper}" "$CORE_ONLY" "${COMPOSE_PROJECT_NAME:-}" "${RESOURCE_PROFILE:-}" "${KIQ_EFFECTIVE_KAFKA_VERSION:-${KAFKA_VERSION:-}}" "$DAEMON_TOPOLOGY" "$ACTIVE_OVERRIDES" "$CHECKS_LOG"
    else
        printf "\nPreflight Summary: verdict=%s (runtime=%s, core_only=%s, topology=%s, pass=%d, warning=%d, unknown=%d, mandatory_unknown=%d, fatal=%d)\n" \
            "$verdict" "${KAFKA_RUNTIME:-zookeeper}" "$CORE_ONLY" "$DAEMON_TOPOLOGY" "$PASS_COUNT" "$WARN_COUNT" "$UNKNOWN_COUNT" "$MANDATORY_UNKNOWN_COUNT" "$FATAL_COUNT"
        if [ -n "$ACTIVE_OVERRIDES" ]; then
            printf "Active overrides: %s\n" "$ACTIVE_OVERRIDES"
        fi
    fi
    exit "$exit_code"
}

if [ "$OUTPUT_JSON" = "false" ]; then
    printf "%b=== KIQ Preflight Check ===%b\n" "$KIQ_BLUE" "$KIQ_NC"
fi

# 1. Load & validate configuration contract
if ! cfg_err="$(kiq_load_runtime_config 2>&1)"; then
    record_check "config_load" "FATAL" "Failed to load runtime configuration: ${cfg_err}"
    emit_report_and_exit
fi
kiq_load_runtime_config >/dev/null 2>&1

if ! val_err="$(kiq_validate_config 2>&1)"; then
    record_check "config_contract" "FATAL" "Configuration validation failed: ${val_err}"
    emit_report_and_exit
else
    if [ "$KAFKA_RUNTIME" = "kraft" ]; then
        record_check "config_contract" "PASS" "Runtime=kraft, Project=${COMPOSE_PROJECT_NAME}, Profile=${RESOURCE_PROFILE}, Kafka=${KIQ_EFFECTIVE_KAFKA_VERSION}, BrokerHeap/Mem=${KAFKA_HEAP_SIZE}/${KAFKA_MEMORY_LIMIT}, ControllerHeap/Mem=${KRAFT_CONTROLLER_HEAP_SIZE}/${KRAFT_CONTROLLER_MEMORY_LIMIT}"
    else
        record_check "config_contract" "PASS" "Runtime=zookeeper, Project=${COMPOSE_PROJECT_NAME}, Profile=${RESOURCE_PROFILE}, Kafka=${KIQ_EFFECTIVE_KAFKA_VERSION}, Heap=${KAFKA_HEAP_SIZE}, MemLimit=${KAFKA_MEMORY_LIMIT}"
    fi
fi

# 2. Docker CLI & Daemon connectivity + daemon topology classification (R08)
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
DAEMON_UUID="$(kiq_get_docker_daemon_id 2>/dev/null || true)"

# Resolve effective Docker endpoint strictly by Docker CLI precedence (R14):
#   1. Explicit DOCKER_CONTEXT (passed via --context to kiq_docker) -> must inspect context
#   2. Else explicit DOCKER_HOST env var
#   3. Else active context from `docker context show` + `docker context inspect`
# NEVER silently assume local_linux if context inspection fails!
ACTIVE_CONTEXT="unknown"
DOCKER_ENDPOINT="unknown"
ENDPOINT_RESOLUTION_FAILED=false

if [ -n "${DOCKER_CONTEXT:-}" ]; then
    ACTIVE_CONTEXT="$DOCKER_CONTEXT"
    if ep_out="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" context inspect "$ACTIVE_CONTEXT" --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" && [ -n "$ep_out" ]; then
        DOCKER_ENDPOINT="$ep_out"
    else
        ENDPOINT_RESOLUTION_FAILED=true
    fi
elif [ -n "${DOCKER_HOST:-}" ]; then
    ACTIVE_CONTEXT="DOCKER_HOST"
    DOCKER_ENDPOINT="$DOCKER_HOST"
else
    if ctx_out="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" context show 2>/dev/null)" && [ -n "$ctx_out" ]; then
        ACTIVE_CONTEXT="$ctx_out"
        if ep_out="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" context inspect "$ACTIVE_CONTEXT" --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" && [ -n "$ep_out" ]; then
            DOCKER_ENDPOINT="$ep_out"
        else
            ENDPOINT_RESOLUTION_FAILED=true
        fi
    else
        ENDPOINT_RESOLUTION_FAILED=true
    fi
fi

HOST_OS="$(uname -s 2>/dev/null || echo 'Unknown')"
if [ "$ENDPOINT_RESOLUTION_FAILED" = "true" ] || [ "$DOCKER_ENDPOINT" = "unknown" ]; then
    DAEMON_TOPOLOGY="unknown"
else
    case "$DOCKER_ENDPOINT" in
        ssh://*|tcp://*|http://*|https://*|tls://*)
            DAEMON_TOPOLOGY="remote_daemon"
            ;;
        unix://*)
            case "${D_OS:-} ${ACTIVE_CONTEXT:-}" in
                *"Docker Desktop"*|*"desktop-linux"*|*"colima"*|*"orbstack"*|*"lima"*)
                    DAEMON_TOPOLOGY="docker_desktop"
                    ;;
                *"WSL"*|*"wsl"*|*"microsoft"*|*"Microsoft"*)
                    DAEMON_TOPOLOGY="wsl2"
                    ;;
                *)
                    if [ "$HOST_OS" = "Linux" ]; then
                        if [ -r /proc/version ] && grep -qiE 'microsoft|wsl' /proc/version 2>/dev/null; then
                            DAEMON_TOPOLOGY="wsl2"
                        else
                            DAEMON_TOPOLOGY="local_linux"
                        fi
                    elif [ "$HOST_OS" = "Darwin" ]; then
                        DAEMON_TOPOLOGY="docker_desktop"
                    else
                        DAEMON_TOPOLOGY="unknown"
                    fi
                    ;;
            esac
            ;;
        *)
            DAEMON_TOPOLOGY="unknown"
            ;;
    esac
fi

record_check "docker_daemon" "PASS" "Connected (topology=${DAEMON_TOPOLOGY}, context=${ACTIVE_CONTEXT}, endpoint=${DOCKER_ENDPOINT}, os=${D_OS}, arch=${D_ARCH}, cpus=${D_NCPU}, driver=${D_DRIVER})"
if [ "$DAEMON_TOPOLOGY" = "unknown" ]; then
    # Mandatory precondition (F02): unresolved daemon identity must fail closed even if storage succeeds
    record_check "daemon_identity" "UNKNOWN" "Mandatory precondition blocked: effective Docker daemon identity/endpoint could not be authoritatively resolved (context=${ACTIVE_CONTEXT}); refusing startup and disabling client-side assumptions" "true"
fi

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

# 7. Memory budget vs Docker daemon capacity (mode-aware & core-only aware, R05)
kafka_heap_mib="$(kiq_size_to_mib "$KAFKA_HEAP_SIZE")"
kafka_mem_mib="$(kiq_size_to_mib "$KAFKA_MEMORY_LIMIT")"
ui_mem_mib="$(kiq_size_to_mib "$KAFKA_UI_MEMORY_LIMIT")"
jmx_mem_mib="$(kiq_size_to_mib "$JMX_EXPORTER_MEMORY_LIMIT")"
aux_mem_mib=$(( ui_mem_mib + jmx_mem_mib ))
if [ "$CORE_ONLY" = "true" ]; then
    aux_mem_mib=0
fi

if [ "$KAFKA_RUNTIME" = "kraft" ]; then
    ctrl_heap_mib="$(kiq_size_to_mib "$KRAFT_CONTROLLER_HEAP_SIZE")"
    ctrl_mem_mib="$(kiq_size_to_mib "$KRAFT_CONTROLLER_MEMORY_LIMIT")"
    total_heap_mib=$(( (kafka_heap_mib * 3) + (ctrl_heap_mib * 3) ))
    total_limits_mib=$(( (kafka_mem_mib * 3) + (ctrl_mem_mib * 3) + aux_mem_mib ))
    if [ "$CORE_ONLY" = "true" ]; then
        budget_label="3x brokers + 3x KRaft controllers (core-only)"
    else
        budget_label="3x brokers + 3x KRaft controllers + aux"
    fi
else
    zk_heap_mib="$(kiq_size_to_mib "$ZK_HEAP_SIZE")"
    zk_mem_mib="$(kiq_size_to_mib "$ZK_MEMORY_LIMIT")"
    total_heap_mib=$(( (kafka_heap_mib * 3) + (zk_heap_mib * 3) ))
    total_limits_mib=$(( (kafka_mem_mib * 3) + (zk_mem_mib * 3) + aux_mem_mib ))
    if [ "$CORE_ONLY" = "true" ]; then
        budget_label="3x brokers + 3x ZooKeeper (core-only)"
    else
        budget_label="3x brokers + 3x ZooKeeper + aux"
    fi
fi

if [[ "${D_MEM_BYTES:-}" =~ ^[0-9]+$ ]] && [ "$D_MEM_BYTES" -gt 0 ]; then
    daemon_mem_mib=$(( D_MEM_BYTES / 1048576 ))
    if [ "$total_heap_mib" -ge "$daemon_mem_mib" ]; then
        record_check "memory_budget" "FATAL" "Requested JVM heap (${total_heap_mib} MiB; ${budget_label}) meets/exceeds Docker daemon RAM (${daemon_mem_mib} MiB). Select a smaller profile (e.g. PROFILE=local-dev)."
    elif [ "$total_limits_mib" -gt "$daemon_mem_mib" ]; then
        record_check "memory_budget" "WARNING" "Sum of container limits (${total_limits_mib} MiB; JVM heap ${total_heap_mib} MiB; ${budget_label}) exceeds Docker daemon RAM (${daemon_mem_mib} MiB); page cache / OOM risk under load."
    else
        record_check "memory_budget" "PASS" "Docker daemon RAM=${daemon_mem_mib} MiB; total JVM heap=${total_heap_mib} MiB; total container limits=${total_limits_mib} MiB (${budget_label})"
    fi
else
    record_check "memory_budget" "UNKNOWN" "Docker daemon memory capacity could not be determined from 'docker info'"
fi

# 8. Required core vs optional auxiliary image availability / pull capability (R05)
if [ "$KAFKA_RUNTIME" = "kraft" ]; then
    CORE_IMAGES="confluentinc/cp-kafka:${KIQ_EFFECTIVE_KAFKA_VERSION}"
    CORE_IMAGE_COUNT=1
else
    CORE_IMAGES="confluentinc/cp-zookeeper:${KIQ_EFFECTIVE_KAFKA_VERSION} confluentinc/cp-kafka:${KIQ_EFFECTIVE_KAFKA_VERSION}"
    CORE_IMAGE_COUNT=2
fi
AUX_IMAGES="${KIQ_EFFECTIVE_UI_IMAGE} ${JMX_EXPORTER_IMAGE}"

if [ "$CORE_ONLY" = "true" ]; then
    REQUIRED_IMAGES="$CORE_IMAGES"
    EXPECTED_IMAGE_COUNT="$CORE_IMAGE_COUNT"
else
    REQUIRED_IMAGES="${CORE_IMAGES} ${AUX_IMAGES}"
    EXPECTED_IMAGE_COUNT=$((CORE_IMAGE_COUNT + 2))
fi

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
    if [ "$CORE_ONLY" = "true" ]; then
        record_check "required_images" "PASS" "All ${EXPECTED_IMAGE_COUNT} pinned required core image(s) (${KAFKA_RUNTIME} core-only) are cached locally"
    else
        record_check "required_images" "PASS" "All ${EXPECTED_IMAGE_COUNT} pinned required images (${KAFKA_RUNTIME} mode) are cached locally"
    fi
fi

# In core-only mode, report optional auxiliary image availability separately (never blocks core startup)
if [ "$CORE_ONLY" = "true" ]; then
    AUX_UNAVAIL=""
    for aux_img in $AUX_IMAGES; do
        if ! kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" image inspect "$aux_img" >/dev/null 2>&1; then
            AUX_UNAVAIL="${AUX_UNAVAIL} ${aux_img}"
        fi
    done
    if [ -n "$AUX_UNAVAIL" ]; then
        record_check "auxiliary_images" "WARNING" "Optional auxiliary image(s) not cached locally (skipped in --core-only mode):${AUX_UNAVAIL}"
    else
        record_check "auxiliary_images" "PASS" "Optional auxiliary images cached locally (not required in --core-only mode)"
    fi
fi

# 9. Authoritative Docker storage check (R08 — never substitute client df for remote/VM daemons)
STORAGE_MEASURED=false
STORAGE_AVAIL_KB=""
STORAGE_SOURCE=""

EXISTING_VOL_COUNT="unknown"
if EXISTING_VOLS="$(kiq_list_owned_volumes standard 2>/dev/null)"; then
    EXISTING_VOL_COUNT="$(printf "%s\n" "$EXISTING_VOLS" | awk 'NF{c++} END{print c+0}')"
fi

# Case A: ONLY for genuine local_linux daemon, host df on DockerRootDir is authoritative
if [ "$DAEMON_TOPOLOGY" = "local_linux" ] && [ -n "${D_ROOT_DIR:-}" ] && [ -d "$D_ROOT_DIR" ]; then
    if df_line="$(df -Pk "$D_ROOT_DIR" 2>/dev/null | awk 'NR==2 {print $4}')"; then
        if [[ "$df_line" =~ ^[0-9]+$ ]]; then
            STORAGE_AVAIL_KB="$df_line"
            STORAGE_MEASURED=true
            STORAGE_SOURCE="local Linux DockerRootDir (${D_ROOT_DIR})"
        fi
    fi
fi

# Case B: docker_desktop / wsl2 / remote_daemon (or unreadable local RootDir) — daemon-side probe via cached Kafka image
if [ "$STORAGE_MEASURED" = "false" ] && [ "${PREFLIGHT_DISABLE_STORAGE_PROBE:-false}" != "true" ]; then
    if kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" image inspect "confluentinc/cp-kafka:${KIQ_EFFECTIVE_KAFKA_VERSION}" >/dev/null 2>&1; then
        if df_line="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" \
            run --rm --entrypoint df "confluentinc/cp-kafka:${KIQ_EFFECTIVE_KAFKA_VERSION}" -Pk /var/lib/kafka/data 2>/dev/null | awk 'NR==2 {print $4}')"; then
            if [[ "$df_line" =~ ^[0-9]+$ ]]; then
                STORAGE_AVAIL_KB="$df_line"
                STORAGE_MEASURED=true
                STORAGE_SOURCE="Docker daemon volume filesystem (topology=${DAEMON_TOPOLOGY}, os=${D_OS}, RootDir=${D_ROOT_DIR})"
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
    # Mandatory storage precondition fails closed by default when unverified (R14).
    # Narrow explicit override PREFLIGHT_ALLOW_UNVERIFIED_STORAGE=true is recorded in output.
    if [ "${PREFLIGHT_ALLOW_UNVERIFIED_STORAGE:-false}" = "true" ]; then
        ACTIVE_OVERRIDES="${ACTIVE_OVERRIDES} PREFLIGHT_ALLOW_UNVERIFIED_STORAGE=true"
        record_check "docker_storage" "UNKNOWN" "Authoritative Docker daemon storage unverified (topology=${DAEMON_TOPOLOGY}, context=${ACTIVE_CONTEXT}); continuing ONLY due to explicit override PREFLIGHT_ALLOW_UNVERIFIED_STORAGE=true" "false"
    else
        record_check "docker_storage" "UNKNOWN" "Mandatory precondition blocked: authoritative Docker daemon volume storage could not be verified (topology=${DAEMON_TOPOLOGY}, context=${ACTIVE_CONTEXT}, RootDir=${D_ROOT_DIR}); pull 'confluentinc/cp-kafka:${KIQ_EFFECTIVE_KAFKA_VERSION}' first ('KAFKA_RUNTIME=${KAFKA_RUNTIME} make pull') or opt in explicitly with PREFLIGHT_ALLOW_UNVERIFIED_STORAGE=true" "true"
    fi
fi

# 10. Host port availability & project ownership check (fail-closed on docker ps failure; no client socket bind for remote daemons) (R08, WP02.8)
PROJECT_PORTS=""
ALL_DOCKER_PORTS=""
PORT_QUERY_FAILED=false

if ! PROJECT_PORTS="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" \
    ps --filter "label=com.docker.compose.project=${COMPOSE_PROJECT_NAME}" --format '{{.Ports}}' 2>&1)"; then
    PORT_QUERY_FAILED=true
fi
if [ "$PORT_QUERY_FAILED" = "false" ] && ! ALL_DOCKER_PORTS="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" \
    ps --format '{{.Label "com.docker.compose.project"}}|{{.Names}}|{{.Ports}}' 2>&1)"; then
    PORT_QUERY_FAILED=true
fi

if [ "$PORT_QUERY_FAILED" = "true" ]; then
    record_check "host_ports" "FATAL" "Failed to query running Docker containers for port conflict detection (fail-closed)"
else
    PORT_CONFLICTS=""
    REMOTE_HOST_PORT_UNVERIFIED=false
    if [ "$KAFKA_RUNTIME" = "kraft" ]; then
        if [ "${KAFKA_SECURITY_MODE:-plaintext}" = "sasl_ssl" ]; then
            # Secure KRaft publishes ONLY external SASL_SSL broker ports (unauthenticated JMX/UI/exporter disabled by default)
            CHECK_PORT_SPECS="
EXTERNAL_KAFKA_1_PORT:${KAFKA_EXTERNAL_BIND_ADDRESS}:${EXTERNAL_KAFKA_1_PORT}
EXTERNAL_KAFKA_2_PORT:${KAFKA_EXTERNAL_BIND_ADDRESS}:${EXTERNAL_KAFKA_2_PORT}
EXTERNAL_KAFKA_3_PORT:${KAFKA_EXTERNAL_BIND_ADDRESS}:${EXTERNAL_KAFKA_3_PORT}
"
            EXPECTED_PORT_COUNT=3
        else
            # Plaintext KRaft publishes external broker + loopback JMX (+ UI/JMX Exporter when not --core-only)
            CHECK_PORT_SPECS="
EXTERNAL_KAFKA_1_PORT:${KAFKA_EXTERNAL_BIND_ADDRESS}:${EXTERNAL_KAFKA_1_PORT}
EXTERNAL_KAFKA_2_PORT:${KAFKA_EXTERNAL_BIND_ADDRESS}:${EXTERNAL_KAFKA_2_PORT}
EXTERNAL_KAFKA_3_PORT:${KAFKA_EXTERNAL_BIND_ADDRESS}:${EXTERNAL_KAFKA_3_PORT}
KAFKA_1_JMX_HOST_PORT:${LOCAL_ADMIN_BIND_ADDRESS}:${KAFKA_1_JMX_HOST_PORT}
KAFKA_2_JMX_HOST_PORT:${LOCAL_ADMIN_BIND_ADDRESS}:${KAFKA_2_JMX_HOST_PORT}
KAFKA_3_JMX_HOST_PORT:${LOCAL_ADMIN_BIND_ADDRESS}:${KAFKA_3_JMX_HOST_PORT}
"
            EXPECTED_PORT_COUNT=6
            if [ "$CORE_ONLY" != "true" ]; then
                CHECK_PORT_SPECS="${CHECK_PORT_SPECS}
KAFKA_UI_HOST_PORT:${LOCAL_ADMIN_BIND_ADDRESS}:${KAFKA_UI_HOST_PORT}
JMX_EXPORTER_HOST_PORT:${LOCAL_ADMIN_BIND_ADDRESS}:${JMX_EXPORTER_HOST_PORT}
"
                EXPECTED_PORT_COUNT=8
            fi
        fi
    else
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
"
        EXPECTED_PORT_COUNT=9
        if [ "$CORE_ONLY" != "true" ]; then
            CHECK_PORT_SPECS="${CHECK_PORT_SPECS}
KAFKA_UI_HOST_PORT:${LOCAL_ADMIN_BIND_ADDRESS}:${KAFKA_UI_HOST_PORT}
JMX_EXPORTER_HOST_PORT:${LOCAL_ADMIN_BIND_ADDRESS}:${JMX_EXPORTER_HOST_PORT}
"
            EXPECTED_PORT_COUNT=11
        fi
    fi

    for spec in $CHECK_PORT_SPECS; do
        IFS=':' read -r p_name p_bind p_port <<< "$spec"
        # Skip if already owned by THIS Compose project
        if printf "%s\n" "$PROJECT_PORTS" | grep -Eq ":${p_port}->"; then
            continue
        fi
        # Check if owned by another Docker container (authoritative on both local and remote daemons)
        other_owner="$(printf "%s\n" "$ALL_DOCKER_PORTS" | awk -F'|' -v proj="$COMPOSE_PROJECT_NAME" -v port=":${p_port}->" '$1 != proj && index($3, port) > 0 {print $2 " (project=" ($1==""?"none":$1) ")"; exit}')"
        if [ -n "$other_owner" ]; then
            PORT_CONFLICTS="${PORT_CONFLICTS} ${p_name}(${p_port} used by container ${other_owner})"
            continue
        fi
        # Local socket bind test ONLY for confirmed local daemons (NEVER for remote_daemon or unknown!) (R14)
        if [ "$DAEMON_TOPOLOGY" = "remote_daemon" ] || [ "$DAEMON_TOPOLOGY" = "unknown" ]; then
            REMOTE_HOST_PORT_UNVERIFIED=true
        elif command -v python3 >/dev/null 2>&1 && [ "${PREFLIGHT_SKIP_HOST_PORT_BIND_TEST:-false}" != "true" ]; then
            bind_rc=0
            python3 -c '
import errno, socket, sys
bind_addr = sys.argv[1]
port = int(sys.argv[2])
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
try:
    s.bind((bind_addr, port))
except OSError as exc:
    if exc.errno == errno.EADDRNOTAVAIL:
        sys.exit(2)
    sys.exit(1)
finally:
    s.close()
' "$p_bind" "$p_port" || bind_rc=$?
            if [ "$bind_rc" -eq 1 ]; then
                PORT_CONFLICTS="${PORT_CONFLICTS} ${p_name}(${p_bind}:${p_port} already in use on host)"
            elif [ "$bind_rc" -eq 2 ]; then
                PORT_CONFLICTS="${PORT_CONFLICTS} ${p_name}(bind address ${p_bind} not available on local host)"
            fi
        fi
    done

    if [ -n "$PORT_CONFLICTS" ]; then
        record_check "host_ports" "FATAL" "Port conflict(s) detected:${PORT_CONFLICTS}"
    elif [ "$REMOTE_HOST_PORT_UNVERIFIED" = "true" ]; then
        record_check "host_ports" "UNKNOWN" "No Docker container port conflicts on remote daemon; non-Docker processes on remote host cannot be verified via client-side socket bind"
    else
        record_check "host_ports" "PASS" "All ${EXPECTED_PORT_COUNT} configured host ports (${KAFKA_RUNTIME} mode) are available or owned by project '${COMPOSE_PROJECT_NAME}'"
    fi
fi

# 11. Docker network overlapping CIDR conflict check (fail-closed on network ls/inspect failure) (R08)
NET_NAME="$(kiq_project_network_name)"
NET_INSPECT_FAILED=false
NET_SUBNET_ROWS=""

if ! NET_IDS="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" network ls --format '{{.Name}}' 2>&1)"; then
    NET_INSPECT_FAILED=true
    NET_ERR_DETAIL="docker network ls failed: $(printf "%s" "$NET_IDS" | head -n 1)"
else
    while IFS= read -r existing_net; do
        [ -z "$existing_net" ] && continue
        existing_subnets=""
        if ! existing_subnets="$(kiq_docker_timeout "$COMMAND_TIMEOUT_SECONDS" network inspect \
            -f '{{range .IPAM.Config}}{{.Subnet}} {{end}}' "$existing_net" 2>&1)"; then
            NET_INSPECT_FAILED=true
            NET_ERR_DETAIL="docker network inspect failed for '${existing_net}': $(printf "%s" "$existing_subnets" | head -n 1)"
            break
        fi
        local_sn=""
        for local_sn in $existing_subnets; do
            [ -z "$local_sn" ] && continue
            NET_SUBNET_ROWS="${NET_SUBNET_ROWS}${existing_net}|${local_sn}"$'\n'
        done
    done <<< "$NET_IDS"
fi

if [ "$NET_INSPECT_FAILED" = "true" ]; then
    record_check "docker_network" "FATAL" "Failed to inspect Docker networks (fail-closed): ${NET_ERR_DETAIL}"
else
    net_conflict_msg=""
    if net_conflict_msg="$(python3 -c '
import ipaddress, sys
target_net = sys.argv[1]
target_cidr = ipaddress.ip_network(sys.argv[2], strict=False)
rows = sys.argv[3]
for line in rows.splitlines():
    if not line.strip() or "|" not in line:
        continue
    name, sn = line.split("|", 1)
    try:
        existing_cidr = ipaddress.ip_network(sn.strip(), strict=False)
    except ValueError:
        continue
    if name == target_net:
        if existing_cidr != target_cidr:
            print(f"Existing project network {target_net} uses subnet {existing_cidr}, conflicting with configured SUBNET={target_cidr}")
            sys.exit(1)
    elif target_cidr.version == existing_cidr.version and target_cidr.overlaps(existing_cidr):
        print(f"Configured SUBNET={target_cidr} overlaps existing unrelated Docker network {name} ({existing_cidr})")
        sys.exit(1)
' "$NET_NAME" "$SUBNET" "$NET_SUBNET_ROWS" 2>&1)"; then
        record_check "docker_network" "PASS" "Network '${NET_NAME}' (subnet ${SUBNET}) has no overlapping CIDR conflicts"
    else
        record_check "docker_network" "FATAL" "${net_conflict_msg}"
    fi
fi

# 12. Cross-environment manifest collision & security boundary check (WP03.1, WP03.4)
if [ -n "${DAEMON_UUID:-}" ]; then
    if env_col_msg="$(kiq_env_check_cross_env_collisions "$DAEMON_UUID" "$COMPOSE_PROJECT_NAME" 2>&1)"; then
        :
    else
        record_check "environment_isolation" "FATAL" "${env_col_msg}"
    fi
fi

if [ "${KAFKA_SECURITY_MODE:-plaintext}" = "sasl_ssl" ]; then
    if ! command -v openssl >/dev/null 2>&1; then
        record_check "security_boundary" "FATAL" "KAFKA_SECURITY_MODE=sasl_ssl requires 'openssl' for TLS certificate lifecycle validation"
    else
        sec_check_ok=true
        if [ -n "${DAEMON_UUID:-}" ]; then
            pf_sec_dir="$(kiq_sec_env_secrets_dir "$DAEMON_UUID" "$COMPOSE_PROJECT_NAME")"
            if [ -e "$pf_sec_dir" ] || [ -L "$pf_sec_dir" ]; then
                if ! pf_sec_err="$(kiq_sec_validate_environment_security "$pf_sec_dir" "$DAEMON_UUID" "$COMPOSE_PROJECT_NAME" 2>&1)"; then
                    record_check "security_material" "FATAL" "Existing environment security material failed validation: $(printf "%s" "$pf_sec_err" | head -n 1)"
                    sec_check_ok=false
                else
                    # R15 + F03: Verify actual container runtime UID/GID secret read access across all 6 nodes.
                    # Passes "qualification" mode so test hooks (KIQ_SEC_CONTAINER_ACCESS_CMD) can NEVER
                    # produce genuine live PASS evidence during qualification!
                    c_acc_out="" c_acc_rc=0
                    c_acc_out="$(kiq_sec_verify_container_secret_access "$pf_sec_dir" "qualification" 2>&1)" || c_acc_rc=$?
                    if [ "$c_acc_rc" -eq 0 ]; then
                        record_check "container_secret_access" "PASS" "Live container runtime confirmed read access to mounted secret files across all 6 nodes ($(printf "%s" "$c_acc_out" | tail -n 1))"
                    elif [ "$c_acc_rc" -eq 3 ]; then
                        record_check "container_secret_access" "UNKNOWN" "Container runtime secret read-access check BLOCKED (image not locally cached; evidence_source=live_runtime_blocked)"
                    elif [ "$c_acc_rc" -eq 4 ]; then
                        record_check "container_secret_access" "UNKNOWN" "Container secret access test hook rejected for qualification (evidence_source=mock_test_hook_rejected; live container verification remains BLOCKED)"
                    else
                        record_check "container_secret_access" "FATAL" "Container runtime cannot read mounted secret files: $(printf "%s" "$c_acc_out" | head -n 1)"
                        sec_check_ok=false
                    fi
                fi
            elif kiq_sec_is_environment_initialized "$DAEMON_UUID" "$COMPOSE_PROJECT_NAME"; then
                record_check "security_material" "FATAL" "Initialized secure environment '${COMPOSE_PROJECT_NAME}' is missing security material at '${pf_sec_dir}' (refusing silent CA regeneration)"
                sec_check_ok=false
            fi
        fi
        if [ "$sec_check_ok" = "true" ]; then
            record_check "security_boundary" "PASS" "Secure KRaft mode active (CONTROLLER:SSL mTLS, INTERNAL/EXTERNAL:SASL_SSL SCRAM-SHA-512, StandardAuthorizer deny-by-default; bind=${KAFKA_EXTERNAL_BIND_ADDRESS})"
        fi
    fi
elif [ "$KAFKA_EXTERNAL_BIND_ADDRESS" != "127.0.0.1" ] || [ "$LOCAL_ADMIN_BIND_ADDRESS" != "127.0.0.1" ]; then
    record_check "security_boundary" "WARNING" "Non-loopback bind configured (external=${KAFKA_EXTERNAL_BIND_ADDRESS}, admin=${LOCAL_ADMIN_BIND_ADDRESS}). PLAINTEXT is unencrypted/unauthenticated; restrict to trusted private networks only."
else
    record_check "security_boundary" "PASS" "Conservative loopback bind addresses active (127.0.0.1); PLAINTEXT not exposed externally"
fi

emit_report_and_exit
