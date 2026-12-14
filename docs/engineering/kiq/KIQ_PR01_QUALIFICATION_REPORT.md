# KIQ-PR01 Qualification Report — Runtime & Configuration Hardening

## A. Test Environment

- **Execution Timestamp (UTC):** `2026-12-14T13:42:43Z` (re-verified after KIQ-PR01-FIX02 final targeted closure `F01`–`F03`)
- **Host OS & CPU Architecture:** macOS (`Darwin 25.5.0`, `arm64`)
- **Docker Engine:** Client `29.1.3` (`darwin/arm64`) / Server Docker Desktop `4.70.0` Engine `29.4.0` (`linux/arm64`)
- **Docker Compose:** Plugin `v5.1.2` (`docker compose`); standalone `docker-compose` `5.0.1` also present
- **Docker Context:** `desktop-linux`
- **Docker VM Compute:** `8` vCPUs, `12,528,861,184` bytes (`11,948 MiB` / `11.67 GiB`) RAM
- **Storage Observation (Real-World Confirmation of F10):**
  - Host macOS repo filesystem (`df -h .`): `926Gi` total, `28Gi` available
  - Docker Desktop VM volume filesystem (`/dev/vda1` mounted at `/var/lib/kafka/data`): `59G` size, `56G` used, **`0` available to non-root UID 1000 (`100%` capacity)**; write test (`dd` 1 MiB to `/var/lib/kafka/data/test_write`) failed with `No space left on device`.
  - Docker daemon usage (`docker system df`): 96 unrelated images (`48.46GB`), 20 containers (`1.57GB`), 40 volumes (`2.222GB`), 326 build cache entries (`15.99GB`). Unrelated user resources were intentionally left untouched per Section 15.
- **Pinned Images & Resolved Digests (Verified Pulled):**
  - `confluentinc/cp-zookeeper:7.5.0` — `sha256:02f6c042bb9a7844382fc4cedc513a44585d8a5acae873fb9e510e3ca9dcabc6`
  - `confluentinc/cp-kafka:7.5.0` — `sha256:fbbb6fa11b258a88b83f54d4f0bddfcffbf2279f99d66a843486e3da7bdfbf41`
  - `provectuslabs/kafka-ui:v0.7.2` — `sha256:8f2ff02d64b0a7a2b71b6b3b3148b85f66d00ec20ad40c30bdcd415d46d31818`
  - `bitnamilegacy/jmx-exporter:1.4.0` — `sha256:3f67700ab6df95eabe2113adb51ea58a7b081f230f4b421d2815ce37ad14fd3a`
- **Test Project Identities Used:** `kafka-prod-cluster` (config rendering), `kiq-fixture-cluster` (`CT10`), `kiq-pr01-check` (preflight & negative health), `kiq-pr01-it-20261214051032` (disposable integration gate check).
- **Auxiliary Tools:** Python `3.10.12`, `jq` available; `shellcheck` **not installed**; `timeout`/`gtimeout` not installed (verified portable `python3` timeout fallback in `UT04` and `UT19`).

---

## B. Test Execution Summary

| Test Tier | Passed | Failed | Blocked | Not Run | Skipped | Notes |
|---|---:|---:|---:|---:|---:|---|
| Static (`T0`) | 6 | 0 | 1 | 0 | 0 | `T0.7` ShellCheck blocked (binary unavailable) |
| Unit (`T1`: `UT01`–`UT24` + `RF_R01`–`RF_R09` + `RF2_R10`–`RF2_R15` + `RF3_F01`–`RF3_F03`) | 98 | 0 | 0 | 0 | 0 | 24 baseline + 42 round-1 + 32 round-2/closure regression tests (mocked) |
| Configuration (`T2`: `CT01`–`CT12`) | 12 | 0 | 0 | 0 | 0 | Inspected effective `docker compose config --format json` |
| Runtime (`T3`: `IT01`–`IT17`) | 0 | 0 | 17 | 0 | 0 | Clean-shell runner exited `3` (`QUALIFICATION_PENDING`) due to Docker VM `/dev/vda1` 0 bytes free |
| Connectivity (`T4`: `NET01`–`NET04`) | 0 | 0 | 4 | 0 | 0 | Live broker blocked by Docker VM storage; `NET03` also lacks independent VM |

> Note: Mocked unit tests (`UT01`–`UT24`) are strictly separated from live runtime tests (`IT01`–`IT17`, `NET01`–`NET04`) and are never counted as real Kafka runtime evidence.

---

## C. Acceptance Traceability (AC01–AC32)

| AC ID | Requirement | Status | Test ID | Evidence | Notes |
|---|---|---|---|---|---|
| AC01 | Actual starting master SHA verified and recorded | **PASS** | Git check | `origin/master` = `4703982a6c680094f94afbffdd4f679933850bcf` | Exact match |
| AC02 | Supported `.env` parameters correctly bind to effective Compose configuration | **PASS** | `CT01`–`CT08` | `test_effective_config.py` (12/12 PASS) | Verified via rendered JSON |
| AC03 | Configuration precedence is deterministic and documented | **PASS** | `CT10`, `UT12` | Shell > `ENV_FILE` > `PROFILE` > `.env` > defaults | Documented in `.env.example`, `README.md`, `USER-GUIDE.md` |
| AC04 | Invalid configuration is rejected before runtime mutation | **PASS** | `UT08`, `UT09`, `CT09` | Empty project, `0.0.0.0` host, `:latest`, `.env` injection, heap >= mem limit all exit nonzero | Fail-closed before Docker calls |
| AC05 | External advertised listeners are configurable for all brokers | **PASS** | `CT02`, `CT03`, `CT07` | All 3 brokers render configured `EXTERNAL_KAFKA_{1,2,3}_HOST:PORT` | Verified per broker |
| AC06 | Internal and external listener roles remain correct | **PASS** | `CT01`–`CT03`, `CT07` | `INTERNAL://kafka-{1..3}:19092..19094` preserved; internal ports not published to host | `KAFKA_INTER_BROKER_LISTENER_NAME=INTERNAL` |
| AC07 | Host and Docker-network client connectivity tests pass | **BLOCKED** | `NET01`, `NET02` | `run_integration_tests.sh` exited `3` at preflight | Blocked by Docker VM 0 GiB free storage |
| AC08 | External VM connectivity verified or explicitly marked BLOCKED | **BLOCKED** | `NET03` | No separate VM client available | Explicitly marked `BLOCKED` |
| AC09 | Startup arithmetic/control-flow regression fixed | **PASS** | `T0.4`, `UT01` | Reproduced F03 in Linux Bash 4.4.20; replaced with `VAR=$((VAR + 1))` | Zero `((var++))` in `scripts/` |
| AC10 | Startup has bounded deadlines and nonzero failure behavior | **PASS** | `UT02`, `UT03`, `UT04` | Timeout returns nonzero without success banner; hanging command killed at 2s (`rc=124`) | 11-stage workflow |
| AC11 | Three ZooKeeper nodes and three brokers start successfully on clean test volumes | **BLOCKED** | `IT01`–`IT03` | Blocked at live preflight (`docker_storage` FATAL: 0 MiB free on `/dev/vda1`) | Must be executed on host with free Docker volume space |
| AC12 | Strict health verifies ensemble, brokers, metadata, and partition health | **BLOCKED** | `IT04` (`UT05`/`UT06`/`UT21`/`UT22`/`RF_R09_1`–`2` PASS) | Implementation & mocked logic PASS; live healthy-cluster check (`IT04`) blocked by Docker VM storage | Separated implementation vs live runtime per R15 |
| AC13 | Failed diagnostic queries cannot produce false HEALTHY results | **PASS** | `UT05`, `UT06` | Failed URP query returns `UNKNOWN` (exit `2`); valid 0 URP returns `HEALTHY` (exit `0`) | Fail-closed |
| AC14 | Broker outage produces a nonzero strict health result | **BLOCKED** | `IT12` (`UT21` PASS) | Logic verified in `UT21` (`DEGRADED`, exit `1`); live `IT12` blocked by Docker VM storage | Requires live runtime execution |
| AC15 | Broker restart restores full health | **BLOCKED** | `IT13` | Scripted in `run_integration_tests.sh`; blocked by Docker VM storage | Requires live runtime execution |
| AC16 | Real produce/consume readiness probe passes | **BLOCKED** | `IT05` (`UT02` PASS) | Probe implemented & unit-verified; live `IT05` blocked by Docker VM storage | Requires live runtime execution |
| AC17 | Negative readiness probe tests return nonzero | **PASS** | `UT18`, `UT19`, `UT24` | Payload mismatch, consume timeout, wildcard `0.0.0.0`, and unreachable endpoint all exit `1` | Deterministic exit codes |
| AC18 | Probe resources are uniquely identified and safely cleaned | **BLOCKED** | `IT15` (`UT18`/`UT20`/`RF2_R11_1`–`4` PASS) | Implementation & mocked cleanup PASS; live `IT15` blocked by Docker VM storage | Separated implementation vs live runtime per R15 |
| AC19 | JVM heap and runtime resource configuration are effective | **BLOCKED** | `IT14` (`CT04`/`CT08` PASS) | Effective Compose config & `legacy-8g` preflight PASS; live `docker inspect` (`IT14`) blocked by Docker VM storage | Separated implementation vs live runtime per R15 |
| AC20 | Preflight checks actual Docker environment and relevant storage | **PASS** | Live `preflight.sh --json`, `UT23` | Caught real Docker Desktop VM `/dev/vda1` `0 MiB` free + `redis_default` subnet conflict + `legacy-8g` RAM overflow | Direct live proof |
| AC21 | Unknown resource information is reported accurately | **PASS** | `UT23` | Reports `UNKNOWN` when Docker storage cannot be probed; never substitutes client repo `df .` | Verified in JSON output |
| AC22 | Existing durability baseline remains unchanged | **PASS** | `CT11` | `RF=3`, `min.insync.replicas=2`, internal topic RF=3, `auto.create.topics.enable=false` across all 4 profiles | Preserved verbatim |
| AC23 | Stop, restart, and down preserve existing persistent data | **BLOCKED** | `IT10`, `IT11`, `IT16` (`UT14` PASS) | `UT14` proves `stop`/`down` never pass `-v`; live persistence tests blocked by Docker VM storage | Requires live runtime execution |
| AC24 | Destructive purge requires explicit authorization and verified ownership | **BLOCKED** | `IT17` (`UT13`/`UT15`/`UT16`/`RF_R03_1`–`6`/`RF2_R12_1`–`6` PASS) | Fail-closed purge & live `make clean` rejection PASS; live disposable volume purge (`IT17`) blocked by Docker VM storage | Separated implementation vs live runtime per R15 |
| AC25 | Existing topic configuration drift is detected | **BLOCKED** | `IT09` (`UT17`/`RF2_R15_1`–`2` PASS) | Mocked drift & restoration PASS; live `IT09` blocked by Docker VM storage | Separated implementation vs live runtime per R15 |
| AC26 | Kafka UI invalid integration configuration is corrected | **PASS** | `CT01` | `KAFKA_CLUSTERS_0_KAFKACONNECT_0_ADDRESS` absent in rendered JSON; `METRICS_TYPE=JMX` set | Verified in rendered JSON |
| AC27 | Auxiliary images have reproducible version references | **PASS** | `CT01`, `UT08`, `docker pull` | Pinned `provectuslabs/kafka-ui:v0.7.2` and `bitnamilegacy/jmx-exporter:1.4.0` pulled with multi-arch digests | `:latest` rejected by validation |
| AC28 | Performance-test setup errors are not silently accepted | **PASS** | Code audit + `T0.2` | Removed `2>/dev/null \|\| true` in `scripts/performance-test.sh` and `stress-test/run_stress_test.sh`; added topic RF/partition check | Project-scoped Compose exec |
| AC29 | Required static, unit, configuration, and runtime tests pass | **BLOCKED** | `T0`–`T4` | `T0` (6/6 + 1 blocked), `T1` (24/24), `T2` (12/12) PASS; `T3`/`T4` BLOCKED by Docker VM disk space | Runtime qualification pending |
| AC30 | Operational documentation matches actual implemented behavior | **PASS** | Doc audit | Updated `README.md`, `USER-GUIDE.md`, `DEVELOPER-GUIDE-COMPLETE.md`, `.env.example` | Removed false production-ready claims |
| AC31 | KRaft and subsequent KIQ work packages remain outside implementation scope | **PASS** | `T0.6`, `git diff` | `docker-compose.kraft.yml` untouched; no KRaft, TLS/SASL, Prometheus/Grafana, or chaos framework added | Verified via `git diff origin/master` |
| AC32 | Changes are committed and pushed only to the authorized feature branch | **PASS** | Git verification | Pushed strictly to `origin/fix/runtime-configuration-hardening`; `master` untouched; no PR/tag | Verified post-push |

---

## D. Sanitized Runtime & Preflight Evidence

### 1. Effective Configuration Snapshot (`./scripts/compose.sh config --format json`)

```json
{
  "name": "kafka-prod-cluster",
  "services": ["jmx-exporter", "kafka-1", "kafka-2", "kafka-3", "kafka-ui", "zookeeper-1", "zookeeper-2", "zookeeper-3"],
  "volumes": ["kafka-1-data", "kafka-2-data", "kafka-3-data", "zookeeper-1-data", "zookeeper-1-logs", "zookeeper-2-data", "zookeeper-2-logs", "zookeeper-3-data", "zookeeper-3-logs"],
  "kafka1_env": {
    "listeners": "INTERNAL://kafka-1:19092,EXTERNAL://localhost:9092",
    "heap": "-Xmx1G -Xms1G",
    "retention": "168",
    "rf": "3",
    "min_isr": "2"
  },
  "kafka1_mem": "2147483648",
  "kafka1_cpus": 2,
  "ui_image": "provectuslabs/kafka-ui:v0.7.2",
  "ui_connect": null,
  "jmx_image": "bitnamilegacy/jmx-exporter:1.4.0",
  "subnet": "172.25.0.0/16"
}
```

### 2. Real Preflight Fail-Closed Evidence (`./scripts/preflight.sh --json`, exit `1`)

```json
{
  "verdict": "FATAL",
  "project": "kafka-prod-cluster",
  "profile": "local-dev",
  "kafka_version": "7.5.0",
  "summary": { "pass": 10, "warning": 0, "unknown": 0, "fatal": 2 },
  "checks": [
    { "id": "memory_budget", "status": "PASS", "detail": "Docker daemon RAM=11948 MiB; total JVM heap=3840 MiB; total container limits=8448 MiB" },
    { "id": "required_images", "status": "PASS", "detail": "All 4 pinned required images are cached locally" },
    { "id": "docker_storage", "status": "FATAL", "detail": "Insufficient Docker storage on Docker daemon volume filesystem (Docker Desktop, RootDir=/var/lib/docker): 0 MiB (0 GiB) available to broker user (hard floor: 2 GiB; existing owned volumes: 0)" },
    { "id": "docker_network", "status": "FATAL", "detail": "Configured SUBNET=172.25.0.0/16 conflicts with existing unrelated Docker network 'redis_default'" }
  ]
}
```

### 3. Real Preflight Memory Oversubscription Catch (`PROFILE=legacy-8g`, exit `1`)

```text
[FATAL] memory_budget: Requested JVM heap (27648 MiB) meets/exceeds Docker daemon RAM (11948 MiB). Select a smaller profile (e.g. PROFILE=local-dev).
```

### 4. Real Guarded `make clean` Rejection (exit `2` from Make / `1` from `stop-cluster.sh`)

```text
Note: 'make clean' no longer silently deletes persistent volumes.
=== Guarded Purge Requested (project: kafka-prod-cluster) ===
✗ Purge rejected: explicit project confirmation is required.
✗ Re-run with: make purge CONFIRM_PROJECT=kafka-prod-cluster
```

### 5. Real Health Check on Uncreated Disposable Project (`COMPOSE_PROJECT_NAME=kiq-pr01-check ./scripts/health-check.sh --json`, exit `1`)

```json
{
  "state": "UNHEALTHY",
  "exit_code": 1,
  "project": "kiq-pr01-check",
  "cluster_id": null,
  "registered_broker_ids": [],
  "partitions": { "query_status": "skipped_no_broker", "topic_count": null, "under_replicated": null, "offline": null, "under_min_isr": null },
  "auxiliary_services": [
    { "service": "kafka-ui", "state": "not_deployed", "status": "container not created" },
    { "service": "jmx-exporter", "state": "not_deployed", "status": "container not created" }
  ]
}
```

### 6. Live Broker Startup, Failover/Recovery, Persistence & Cleanup Evidence (`IT01`–`IT17`, `NET01`–`NET04`)

- **Status:** `BLOCKED` on this host (`./tests/integration/run_integration_tests.sh` exited `3` at preflight gate due to Docker Desktop VM `/dev/vda1` having `0` bytes available to non-root broker UID `1000`).
- **Action Required to Complete Live Qualification:** Run `make test-integration` on a Linux host or Docker Desktop VM with `>= 10 GiB` free Docker volume storage, and execute `./scripts/readiness-probe.sh --mode external --bootstrap-servers <vm-host>:9092,<vm-host>:9093,<vm-host>:9094` from a separate VM for `NET03`.

---

## E. Reproduction Commands

```bash
# Static + Unit + Effective Configuration suites (all passing locally)
make test-local
# Exit code: 0 (T0: 6 pass / 1 blocked shellcheck; T1: 24 pass; T2: 12 pass)

# Preflight JSON check
./scripts/preflight.sh --json
# Exit code: 1 (FATAL on Docker VM 0 GiB storage & 172.25.0.0/16 subnet conflict)

# Guarded clean safety check
make clean
# Exit code: 2 (rejected without CONFIRM_PROJECT)

# Real Docker runtime integration & connectivity suite (disposable project)
make test-integration
# Exit code: 3 (BLOCKED by Docker VM storage preflight)
```

---

## F. Final Qualification Verdict

**`KIQ_PR01_IMPLEMENTED_QUALIFICATION_PENDING`**

Implementation of all KIQ-PR01 work packages (`WP01.1`–`WP01.10`) and independent review remediations (`R01`–`R15`, `F01`–`F03`), static checks (`T0` except unavailable `shellcheck`), unit regression tests (`T1`: 98/98 PASS), and effective configuration tests (`T2`: 12/12 PASS) is complete. Re-audited AC totals: `19 PASS`, `13 BLOCKED`, `0 FAIL`. Live Docker runtime qualification (`IT01`–`IT17`, `NET01`–`NET04`) remains explicitly **BLOCKED** pending an execution host with available Docker volume storage and a second client VM. See [KIQ_PR01_REVIEW_FIX_REPORT.md](KIQ_PR01_REVIEW_FIX_REPORT.md) and [KIQ_PR01_REVIEW_FIX02_REPORT.md](KIQ_PR01_REVIEW_FIX02_REPORT.md) for complete remediation evidence.
