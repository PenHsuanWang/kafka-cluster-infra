# KIQ-PR01 Implementation Report — Runtime & Configuration Hardening

## A. Executive Summary

- **Work Package:** KIQ-PR01 — Runtime & Configuration Hardening (Phase I — Infrastructure Foundation, Priority P0)
- **Implementation Status:** Complete (all ten work items WP01.1–WP01.10 implemented; all confirmed baseline defects F01–F18 and independent review findings R01–R09 addressed — see [KIQ_PR01_REVIEW_FIX_REPORT.md](KIQ_PR01_REVIEW_FIX_REPORT.md))
- **Qualification Status:**
  - T0 Static Validation: 6 PASS, 0 FAIL, 1 BLOCKED (`shellcheck` not installed)
  - T1 Unit Regression Tests (`UT01`–`UT24` + `RF_R01_1`–`RF_R09_4`): 66 PASS, 0 FAIL
  - T2 Effective Configuration Tests (`CT01`–`CT12`): 12 PASS, 0 FAIL
  - T3 Real Docker Runtime Integration (`IT01`–`IT17`): BLOCKED by Docker Desktop VM `/dev/vda1` storage exhaustion (`0 MiB` available to non-root broker UID 1000; unrelated user images/volumes/build cache intentionally preserved per Section 15)
  - T4 Connectivity Qualification (`NET01`–`NET04`): BLOCKED (`NET01`/`NET02`/`NET04` live broker blocked by Docker VM storage; `NET03` blocked by absence of an independent remote VM; `NET04` endpoint-rejection logic verified via unit tests `UT24` and `RF_R05_*`)
- **Overall Verdict:** **`KIQ_PR01_IMPLEMENTED_QUALIFICATION_PENDING`**

---

## B. Git Baseline

- **Repository URL:** `https://github.com/PenHsuanWang/kafka-cluster-infra`
- **Starting `origin/master` SHA:** `4703982a6c680094f94afbffdd4f679933850bcf` (`feat: Add remote Kafka cluster testing support`)
- **Feature Branch:** `fix/runtime-configuration-hardening`
- **Baseline Match:** Exact match with project-owner reference SHA (`4703982a6c680094f94afbffdd4f679933850bcf`)
- **Delivery Commits:** Six logical commits on `fix/runtime-configuration-hardening` (see `git log --oneline origin/master..HEAD` and final handoff summary for exact tip SHA after push; no force push, no merge to `master`, no PR, no release tag).

---

## C. Baseline Findings Resolution (F01–F18)

| ID | Original Behavior | Reproduction Result | Root Cause | Implemented Correction | Regression Test | Final Status |
|---|---|---|---|---|---|---|
| **F01** | All 3 brokers hardcoded `EXTERNAL://localhost:9092..9094` | Reproduced via `docker compose config` with `EXTERNAL_KAFKA_1_HOST=10.0.0.1` still outputting `localhost:9092` | `docker-compose.yml` ignored `EXTERNAL_KAFKA_*_HOST` | Bound `EXTERNAL://${EXTERNAL_KAFKA_{1,2,3}_HOST:-localhost}:${EXTERNAL_KAFKA_{1,2,3}_PORT:-9092..9094}`; rejected `0.0.0.0` advertised hosts | `CT02`, `CT03`, `CT07`, `UT08`, `UT24` | **RESOLVED** |
| **F02** | `.env` variables were largely unbound in Compose | Reproduced via `docker compose config` with overrides ignored for host, heap, retention, subnet | Missing `${VAR:-default}` interpolations in `docker-compose.yml` and inconsistent script loading | Added `.env.example`, bound all supported parameters in `docker-compose.yml`, unified safe parser in `scripts/lib/runtime.sh` and `scripts/compose.sh` | `CT01`–`CT10`, `UT12` | **RESOLVED** |
| **F03** | `((ZK_READY++))` and `((KAFKA_READY++))` under `set -e` return exit 1 when starting from 0 | Reproduced: `ZK_READY=0; ((ZK_READY++))` exited `1` on macOS Bash 3.2 and aborted `set -e` in Linux Bash 4.4.20 (`cp-kafka:7.5.0`) | Post-increment of `0` evaluates to `0` (falsey in Bash arithmetic) | Replaced all counters with `VAR=$((VAR + 1))` and `kiq_inc`; audited via `T0.4` static guard | `T0.4`, `UT01` | **RESOLVED** |
| **F04** | Startup readiness loops could time out and still print `Cluster Started Successfully` | Confirmed by code inspection of baseline `scripts/start-cluster.sh` lines 59–100 | Loop ended without verifying `ZK_READY == 3` / `KAFKA_READY == 3` | Added explicit 11-stage fail-closed orchestration with finite deadlines, bounded commands, and diagnostic failure reporting | `UT02`, `UT03`, `UT04` | **RESOLVED** |
| **F05** | `health-check.sh` printed `FAILED` while still exiting `0` | Confirmed by code inspection of baseline `scripts/health-check.sh` lines 21–43, 53–58 | Individual check failures were only echoed, never tracked into exit code | Implemented deterministic health state machine (`HEALTHY=0`, `DEGRADED=1`, `UNHEALTHY=1`, `UNKNOWN=2`) with `--json` output | `UT05`, `UT21`, `UT22` | **RESOLVED** |
| **F06** | `grep -c "ApiVersion" \|\| echo "0"` emitted duplicate `0\n0` causing `[ "$STATUS" -gt "0" ]` integer syntax error | Reproduced: `STATUS=[0\n0]` and `[ "$STATUS" -gt "0" ]` failed with exit `2` | `grep -c` prints `0` AND exits `1` on zero matches, triggering `\|\| echo "0"` | Separated command execution status checks from record counting via `awk` | `T0.4`, `UT05`, `UT06` | **RESOLVED** |
| **F07** | `health-check.sh` assigned Kafka consumer group output to Bash reserved variable `GROUPS` | Reproduced: `GROUPS=my-group` yielded OS GID `1000` in Linux Bash 4.4.20 and exited `1` in macOS Bash 3.2 | `GROUPS` is a Bash built-in read-only/special array variable | Renamed to `CONSUMER_GROUP_LIST` and guarded via `T0.4` static check | `T0.4`, `UT07` | **RESOLVED** |
| **F08** | `health-check.sh` invoked nonexistent `kafka-metadata` CLI and suppressed URP command errors | Reproduced: `/usr/bin/kafka-metadata` does not exist in `cp-kafka:7.5.0`; baseline `\|\| echo "0"` masked URP failures | KRaft-only command used on ZooKeeper runtime; error suppression converted failures into `0` | Replaced with native 7.5.0 `kafka-broker-api-versions`, `kafka-cluster cluster-id`, and fail-closed `kafka-topics --describe` (`--under-replicated-partitions`, `--unavailable-partitions`, `--under-min-isr-partitions`) | `T0.4`, `UT05`, `UT06`, `UT21`, `UT22` | **RESOLVED** |
| **F09** | Scripts and `Makefile` hardcoded legacy `docker-compose` CLI | Confirmed across baseline `Makefile`, `start-cluster.sh`, `stop-cluster.sh`, `health-check.sh` | Hardcoded legacy binary invocation | `kiq_detect_compose_cmd` prefers modern `docker compose`, allows documented `docker-compose` v2+ fallback with warning, and rejects unsupported v1.x | `UT10`, `UT11` | **RESOLVED** |
| **F10** | Preflight checked `df -BG .` on the repository filesystem | Reproduced in real life: macOS host `df -h .` reported `28Gi` free while Docker Desktop VM `/dev/vda1` (`/var/lib/kafka/data`) had `0` bytes free to non-root (`ENOSPC`) | Repository filesystem != Docker daemon volume filesystem (and BSD `df` lacks `-BG`) | `scripts/preflight.sh` inspects `docker info` (`DockerRootDir`, OS/context) and probes actual daemon volume storage; reports `UNKNOWN` if unmeasurable rather than fabricating from host `df .` | `UT23`, live `preflight.sh` execution | **RESOLVED** |
| **F11** | All 3 brokers hardcoded `KAFKA_HEAP_OPTS: -Xmx8G -Xms8G` | Reproduced via `docker compose config` ignoring `KAFKA_HEAP_SIZE` | Hardcoded YAML value | Bound `KAFKA_HEAP_OPTS: -Xmx${KAFKA_HEAP_SIZE:-1G} -Xms${KAFKA_HEAP_SIZE:-1G}`, added `mem_limit`/`cpus`, created 4 profiles (`local-dev`, `integration`, `performance`, `legacy-8g`), and fixed duplicate `-XX:+UseG1GC` on `kafka-2` | `CT04`, `CT08`, `UT09` | **RESOLVED** |
| **F12** | `stop-cluster.sh` interactively chained `stop` -> `down` -> `down -v`; `make clean` ran `docker-compose down -v` without confirmation | Confirmed in baseline `scripts/stop-cluster.sh` and `Makefile` | Unsafe destructive lifecycle coupling | Split into non-interactive `stop`, `down`, and guarded `purge --confirm-project <project>` verifying ownership labels; `make clean` converted to guarded alias | `UT14`, `UT15`, `UT16`, live `make clean` check | **RESOLVED** |
| **F13** | `create-topics.sh` relied on `--if-not-exists` without verifying existing topic configuration | Confirmed in baseline `scripts/create-topics.sh` | `--if-not-exists` ignores drifted partitions, RF, or configs | Rewrote `scripts/create-topics.sh` to check existence, create missing topics, and verify actual partitions, RF, and effective `kafka-configs` for all 5 topics; fails on drift without modifying existing data | `UT17`, `IT07`–`IT09` (scripted) | **RESOLVED** |
| **F14** | `kafka-ui` configured `KAFKA_CLUSTERS_0_KAFKACONNECT_0_ADDRESS: http://kafka-1:9999` | Reproduced in `docker compose config` | Kafka Connect URL pointed at Kafka JMX RMI port | Removed invalid `KAFKACONNECT` variable; added `KAFKA_CLUSTERS_0_METRICS_TYPE: JMX` and HTTP `/actuator/health` healthcheck | `CT01` | **RESOLVED** |
| **F15** | Scripts hardcoded `docker exec kafka-1` and fixed global `container_name` | Confirmed across baseline scripts, `Makefile`, and `docker-compose.yml` | No Compose project scoping | Removed hardcoded `container_name` (preserving all service names, hostnames, and volume keys); routed all execs through project-scoped `docker compose -p ... exec -T` with `working_dir` ownership verification | `CT12`, `UT12`, `UT13` | **RESOLVED** |
| **F16** | No bounded end-to-end produce/consume readiness probe existed | Confirmed in baseline repo | Only container/API checks existed | Implemented `scripts/readiness-probe.sh` (`internal`, `docker-net`, `host`, `external` modes) verifying metadata, cluster ID, RF=3/min.isr=2 topic creation, full ISR, `acks=all` produce, exact payload consume, and scoped cleanup | `UT18`, `UT19`, `UT20`, `UT24` | **RESOLVED** |
| **F17** | `kafka-ui` and `jmx-exporter` used floating `:latest` tags (and `bitnami/jmx-exporter` removed version tags + had broken 3-arg `command` / missing `hostPort`) | Reproduced via `docker manifest inspect` and image entrypoint inspection | Unpinned auxiliary images and standalone JMX exporter config mismatch | Pinned `provectuslabs/kafka-ui:v0.7.2` and `bitnamilegacy/jmx-exporter:1.4.0` (both verified multi-arch amd64/arm64); added `hostPort: kafka-1:9999` to `config/jmx-exporter-config.yml` and fixed 2-arg `command`; rejected `:latest` in config validation | `CT01`, `UT08` | **RESOLVED** |
| **F18** | `performance-test.sh` (and `stress-test/run_stress_test.sh`) suppressed topic creation failures with `2>/dev/null \|\| true` | Confirmed in baseline scripts | Error suppression hid setup failures | Replaced with fail-closed topic check/create and partition/RF verification using project-scoped Compose exec | `T0.2`, code audit | **RESOLVED** |

---

## D. Implementation Scope (WP01.1–WP01.10)

| Work Item | Files Changed / Added | Implemented Behavior & Impact | Deferred Work |
|---|---|---|---|
| **WP01.1 Configuration Contract** | `.env.example`, `.env`, `.gitignore`, `docker-compose.yml`, `scripts/lib/runtime.sh`, `scripts/compose.sh` | Single non-executing `.env` parser; deterministic precedence (`Shell > ENV_FILE > PROFILE > .env > defaults`); cross-parameter validation before runtime mutation. Backward-compatible `.env` retained with safe local-dev defaults. | Secrets/credentials management (PR03) |
| **WP01.2 Advertised Listener & Connectivity** | `docker-compose.yml`, `.env.example`, `.env`, `scripts/readiness-probe.sh` | Separate `INTERNAL` and `EXTERNAL` listeners; host port overrides propagate to `KAFKA_ADVERTISED_LISTENERS`; loopback-only default bind (`127.0.0.1`); internal ports `19092..19094` no longer published to host; wildcard `0.0.0.0` advertised host rejected. | TLS/SASL/ACL security (PR03) |
| **WP01.3 Compose CLI & Runtime Context** | `scripts/lib/runtime.sh`, `scripts/compose.sh`, `Makefile` | Prefers `docker compose` plugin; supports documented `docker-compose` v2+ fallback; rejects v1.x; removes `eval` and `chmod` side effects; verifies project working-directory ownership; adds `preflight`, `readiness`, `down`, `purge` Makefile targets. | Multi-environment isolated security topologies (PR03) |
| **WP01.4 Startup Reliability** | `scripts/start-cluster.sh`, `scripts/lib/runtime.sh` | 11-stage fail-closed startup with finite deadlines, portable bounded command timeouts (`timeout`/`gtimeout`/`python3`/POSIX watchdog), idempotent reconciliation, and non-destructive failure diagnostics. | Automated failover drills (PR08) |
| **WP01.5 Cluster Health Qualification** | `scripts/health-check.sh` | Structured container inspection, ZooKeeper `srvr` leader/follower quorum verification, broker registration & consistent Cluster ID check, fail-closed partition checks (URP, offline, under-min-ISR), separate auxiliary service status, non-blocking resource telemetry, `--json` output, deterministic exit codes `0/1/2`. | Prometheus/Grafana alerting (PR04) |
| **WP01.6 End-to-End Readiness Probe** | `scripts/readiness-probe.sh` | Bounded E2E probe with reserved `kiq-readiness-probe-<run_id>` topic prefix, RF=3, `min.insync.replicas=2`, full ISR verification, `acks=all` produce, exact payload consume, strictly scoped single-topic cleanup, and 4 client modes (`internal`, `docker-net`, `host`, `external`). | Continuous workload & integrity ledger (PR06) |
| **WP01.7 Resource Configuration Profiles** | `config/profiles/{local-dev,integration,performance,legacy-8g}.env`, `docker-compose.yml` | Single 3-broker architecture with RF=3 and min ISR=2 preserved across all profiles; effective `mem_limit` and `cpus` limits; validation rejecting insufficient headroom between heap and container memory limit; historical `8G` heap preserved in `legacy-8g.env`. | Environment isolation security profiles (PR03) |
| **WP01.8 Resource & Storage Preflight** | `scripts/preflight.sh` | Checks config, daemon, Compose CLI/config, project identity, architecture, memory budget vs daemon RAM, authoritative Docker storage (distinguishing client vs daemon storage and reporting `UNKNOWN` when unmeasurable), image availability/pullability, port ownership (allowing idempotent restarts), subnet conflicts, and PLAINTEXT security boundary. | Disk/network fault injection (PR09) |
| **WP01.9 Safe Lifecycle, Topics, Aux & Perf** | `scripts/stop-cluster.sh`, `scripts/create-topics.sh`, `scripts/performance-test.sh`, `stress-test/run_stress_test.sh`, `config/jmx-exporter-config.yml`, `Makefile` | Non-interactive `stop`/`down` preserving volumes; guarded `purge` verifying exact project name and volume ownership labels; drift-detecting idempotent topic management for all 5 baseline topics; fixed `kafka-ui` & `jmx-exporter`; fail-closed perf topic setup. | Topic alteration/reconciliation plans (PR05) |
| **WP01.10 Regression Tests & Docs** | `tests/`, `README.md`, `USER-GUIDE.md`, `DEVELOPER-GUIDE-COMPLETE.md`, `docs/engineering/kiq/` | Lightweight Bash + Python stdlib test suites (`T0`, `T1` UT01–UT24, `T2` CT01–CT12, `T3/T4` IT01–IT17/NET01–NET04); accurate non-overclaiming docs and engineering reports. | CI workflow automation (deferred per Section 15) |

---

## E. Configuration Contract

All parameters are parsed safely without shell execution via `scripts/lib/runtime.sh`.

**Precedence (highest to lowest):**
1. Process environment variables
2. Explicit `ENV_FILE`
3. Named resource preset `PROFILE` (`config/profiles/<PROFILE>.env`)
4. Repository root `.env`
5. Compose / library defaults

| Variable | Default | Unit / Format | Purpose | Validation Rule |
|---|---|---|---|---|
| `COMPOSE_PROJECT_NAME` | `kafka-prod-cluster` | `^[a-z0-9][a-z0-9_-]*$` | Compose project identity | Non-empty, valid Compose project name; verified against existing container `working_dir` |
| `KAFKA_VERSION` | `7.5.0` | Image tag | Confluent Kafka & ZooKeeper baseline | Non-empty, not `latest`; must equal `7.5.0` unless `ALLOW_UNQUALIFIED_KAFKA_VERSION=true` |
| `KAFKA_UI_IMAGE` | `provectuslabs/kafka-ui:v0.7.2` | `repo:tag` or `@sha256` | Pinned Kafka UI image | Explicit tag/digest required; `:latest` rejected unless `ALLOW_FLOATING_AUX_IMAGES=true` |
| `JMX_EXPORTER_IMAGE` | `bitnamilegacy/jmx-exporter:1.4.0` | `repo:tag` or `@sha256` | Pinned JMX Exporter image | Explicit tag/digest required; `:latest` rejected unless `ALLOW_FLOATING_AUX_IMAGES=true` |
| `EXTERNAL_KAFKA_{1,2,3}_HOST` | `localhost` | Hostname or IPv4 | External advertised host per broker | Non-empty; rejects `0.0.0.0`, `::`, `*`, whitespace, scheme, or embedded port |
| `EXTERNAL_KAFKA_{1,2,3}_PORT` | `9092`, `9093`, `9094` | TCP port (`1..65535`) | Published & advertised external broker port | Valid port; no duplicate host ports across services |
| `KAFKA_EXTERNAL_BIND_ADDRESS` | `127.0.0.1` | IPv4 address | Host bind IP for external Kafka ports | Valid IPv4; warns when non-loopback (PLAINTEXT boundary) |
| `LOCAL_ADMIN_BIND_ADDRESS` | `127.0.0.1` | IPv4 address | Host bind IP for ZK, JMX, UI, JMX Exporter | Valid IPv4; warns when non-loopback |
| `ZK_{1,2,3}_HOST_PORT` | `2181`, `2182`, `2183` | TCP port | Local host ports for ZooKeeper nodes | Valid unique TCP port |
| `KAFKA_{1,2,3}_JMX_HOST_PORT` | `9999`, `10000`, `10001` | TCP port | Local host ports for broker JMX | Valid unique TCP port |
| `KAFKA_UI_HOST_PORT` | `8080` | TCP port | Host port for Kafka UI | Valid unique TCP port |
| `JMX_EXPORTER_HOST_PORT` | `5556` | TCP port | Host port for JMX Exporter | Valid unique TCP port |
| `RESOURCE_PROFILE` | `local-dev` | Profile name | Active resource profile label | Matches preset in `config/profiles/` when `PROFILE` used |
| `KAFKA_HEAP_SIZE` | `1G` | `[0-9]+[MG]` (`>=256M`) | Broker JVM `-Xmx`/`-Xms` | Must leave `>= 256 MiB` headroom below `KAFKA_MEMORY_LIMIT` |
| `KAFKA_MEMORY_LIMIT` | `2G` | `[0-9]+[MG]` | Broker Docker `mem_limit` | Strictly `>= KAFKA_HEAP_SIZE + 256M` |
| `KAFKA_CPU_LIMIT` | `2.0` | Decimal vCPUs | Broker Docker `cpus` limit | Positive decimal `> 0` |
| `ZK_HEAP_SIZE` | `256M` | `[0-9]+[MG]` (`>=128M`) | ZooKeeper JVM `-Xmx`/`-Xms` | Must leave `>= 128 MiB` headroom below `ZK_MEMORY_LIMIT` |
| `ZK_MEMORY_LIMIT` | `512M` | `[0-9]+[MG]` | ZooKeeper Docker `mem_limit` | Strictly `>= ZK_HEAP_SIZE + 128M` |
| `ZK_CPU_LIMIT` | `0.5` | Decimal vCPUs | ZooKeeper Docker `cpus` limit | Positive decimal `> 0` |
| `KAFKA_UI_MEMORY_LIMIT` / `CPU_LIMIT` | `512M` / `0.5` | Size / vCPUs | Kafka UI container limits | Memory `>= 256M`, CPU `> 0` |
| `JMX_EXPORTER_MEMORY_LIMIT` / `CPU_LIMIT` | `256M` / `0.25` | Size / vCPUs | JMX Exporter container limits | Memory `>= 128M`, CPU `> 0` |
| `LOG_RETENTION_HOURS` | `168` | Integer hours | Broker `log.retention.hours` | Positive integer `>= 1` |
| `SUBNET` | `172.25.0.0/16` | IPv4 CIDR (`/8..30`) | Docker bridge subnet | Valid IPv4 CIDR; checked for overlapping CIDR conflicts in preflight |
| `COMPOSE_UP_TIMEOUT_SECONDS` | `180` | Integer seconds | Bounded `docker compose up/stop/down` deadline | Positive integer `>= 1` |
| `ZK_STARTUP_TIMEOUT_SECONDS` | `120` | Integer seconds | ZooKeeper readiness deadline | Positive integer `>= 1` |
| `KAFKA_STARTUP_TIMEOUT_SECONDS` | `240` | Integer seconds | Broker registration deadline | Positive integer `>= 1` |
| `READINESS_PROBE_TIMEOUT_SECONDS` | `90` | Integer seconds | End-to-end probe deadline | Positive integer `>= 1` |
| `READINESS_POLL_INTERVAL_SECONDS` | `2` | Integer seconds | Readiness polling interval | Positive integer `>= 1` |
| `COMMAND_TIMEOUT_SECONDS` | `15` | Integer seconds | Per-command execution timeout | Positive integer `>= 1` |
| `PREFLIGHT_WARN_DISK_GB` / `MIN_DISK_GB` | `10` / `2` | Integer GiB | Docker storage WARN / FATAL thresholds | Positive integers with `WARN >= MIN` |

---

## F. Safety and Data Preservation

- **Non-destructive defaults:** `make start`, `make stop`, `make restart`, and `make down` never pass `-v`/`--volumes` and never remove Docker volumes.
- **Failure preservation:** `scripts/start-cluster.sh` preserves all persistent volumes and container logs on failure at any stage and never auto-purges.
- **Guarded purge:** `scripts/stop-cluster.sh purge` (and `make purge` / `make clean`) requires `--confirm-project <exact-COMPOSE_PROJECT_NAME>`, verifies project working-directory ownership, rejects Compose definitions containing external volumes, runs `docker compose down --remove-orphans` (without `-v`), and removes ONLY volumes passing `kiq_is_owned_volume` (`com.docker.compose.project` label match + `<project>_` name prefix + known volume key). Unscoped `docker system prune` and `docker volume prune` are never used.
- **Topic drift protection:** `scripts/create-topics.sh` never deletes, recreates, or alters existing topics when drift is detected.
- **Scoped probe cleanup:** `scripts/readiness-probe.sh` creates only `kiq-readiness-probe-<run_id>` (without `--if-not-exists`) and deletes only that exact validated topic name.

---

## G. Known Limitations & Environment Blockers

1. **Docker Desktop VM storage exhaustion on implementation host:** The host Docker Desktop Linux VM virtual disk (`/dev/vda1`) currently has `59G` size, `56G` used, `0` available bytes to non-root broker UID `1000` (`ENOSPC` confirmed on `/var/lib/kafka/data`), blocking live execution of `IT01`–`IT17`, `NET01`, `NET02`, and live `NET04`. Per Section 15, unrelated Docker images/volumes/build cache and Docker Desktop settings were NOT modified.
2. **Independent remote VM unavailable:** `NET03` (separate VM client connectivity) could not be executed in this environment and remains `BLOCKED` for verification on a dedicated two-VM setup.
3. **ShellCheck unavailable:** `shellcheck` is not installed on the implementation host; `T0.7` is recorded as `BLOCKED` / `NOT_RUN`.
4. **PLAINTEXT security boundary:** PR01 retains PLAINTEXT listeners without TLS/SASL/ACL (deferred to **KIQ-PR03**).
5. **Deferred work packages:** KRaft migration (`docker-compose.kraft.yml` untouched, **KIQ-PR02**), full observability (**KIQ-PR04**), admin toolkit (**KIQ-PR05**), continuous workload engine (**KIQ-PR06**), and fault injection (**KIQ-PR07–PR09**) remain outside PR01 scope.
