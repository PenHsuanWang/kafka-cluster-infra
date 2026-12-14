# KIQ-PR02 Implementation Report — Modern Kafka & KRaft Architecture

## 1. Executive Summary & Verdict

- **Work Package:** KIQ-PR02 — Modern Kafka & KRaft Architecture (Phase I — Infrastructure Foundation, Priority P0)
- **Implementation Status:** Complete across all ten engineering work packages (`WP02.1`–`WP02.10`), all twelve baseline KRaft findings (`K01`–`K12`), independent review remediation round 1 (`KIQ-PR02-FIX01`: `R01`–`R08`; see `docs/engineering/kiq/KIQ_PR02_REVIEW_FIX_REPORT.md`), and round 2 lifecycle safety closure (`KIQ-PR02-FIX02`: `R09`–`R12`; see `docs/engineering/kiq/KIQ_PR02_REVIEW_FIX02_REPORT.md`).
- **Qualification Status:** Local non-destructive tiers (`T0` static except unavailable `shellcheck`, `T1` unit/regression: `98` PR01 + `24` PR02 + `36` PR02 FIX01 + `24` PR02 FIX02 = `182/182 PASS`, `T2` effective Compose JSON: `12` legacy + `15` KRaft = `27/27 PASS`) passed with zero failures. Live Docker runtime qualification for both KRaft (`KI01`–`KI20`, `KN01`–`KN05`) and legacy ZooKeeper (`IT01`–`IT17`, `NET01`–`NET04`) remains **BLOCKED** by Docker Desktop VM `/dev/vda1` storage exhaustion (`0 MiB` free to broker UID `1000`, preventing image pull/volume writes without touching unrelated user Docker resources) and absence of a second remote client VM (`KN03`/`NET03`).
- **Overall Verdict:** **`KIQ_PR02_IMPLEMENTED_QUALIFICATION_PENDING`**

---

## 2. Git Baseline & Delivery Status

- **Repository:** `https://github.com/PenHsuanWang/kafka-cluster-infra`
- **Verified Starting `origin/master` SHA:** `6aad04bd9ed7fc255563ed4ccf7066a0d4003d95` (`Merge pull request #2 from PenHsuanWang/fix/runtime-configuration-hardening`)
- **Feature Branch:** `feature/modern-kraft-runtime`
- **Delivery Policy:** Committed and pushed strictly to `origin/feature/modern-kraft-runtime`; no Pull Request, merge, release tag, or KIQ-PR03 work initiated.

---

## 3. Selected Kafka Distribution & Compatibility Matrix (WP02.1)

| Component | Legacy (`KAFKA_RUNTIME=zookeeper`) | Modern (`KAFKA_RUNTIME=kraft`) | Multi-Arch | Digest / Lifecycle |
|---|---|---|---|---|
| Kafka Broker / Controller | `confluentinc/cp-kafka:7.5.0` (Apache Kafka 3.5) | **`confluentinc/cp-kafka:8.2.5`** (Apache Kafka `4.2`, Java 17+, UBI 9, build `8.2.5-3-ubi9`) | `linux/amd64`, `linux/arm64` | Multi-arch list: `sha256:6b896a7b795f72f117247be497bead09c5b13878ca87949ec6dfa2eff23fbf68`; `amd64`: `sha256:67e4ec21a6e04d3863a10d24f732e402aed3a5a90ec57dbb925dce35a7afc008`; `arm64`: `sha256:87ca110eb382522f92f2ea7741deb6dd1603ac779479d3acb60bd2cd7c533948`. CP 8.2 GA `2026-03-04`, Community EOS `2027-03-04`. |
| ZooKeeper | `confluentinc/cp-zookeeper:7.5.0` | Removed | `linux/amd64`, `linux/arm64` | Legacy mode only |
| Optional Kafka UI | `provectuslabs/kafka-ui:v0.7.2` | **`kafbat/kafka-ui:v1.5.1`** | `linux/amd64`, `linux/arm64` | `sha256:c0585fdfed6a9b8adedc3b0965113d4a84f292d61e58a2c7dcc603394defb7d1`. Replaces archived `provectuslabs/kafka-ui:v0.7.2` (incompatible with Kafka 4.x APIs). |
| Optional JMX Exporter | `bitnamilegacy/jmx-exporter:1.4.0` | `bitnamilegacy/jmx-exporter:1.4.0` | `linux/amd64`, `linux/arm64` | Shared pinned multi-arch exporter |

### Selection Justification & CLI Compatibility

- `confluentinc/cp-kafka:8.2.5` (published `2026-11-24`) is the latest out-of-band security/maintenance patch in the Confluent Platform 8.2 Community series, providing Apache Kafka 4.2 (pure KRaft, ZooKeeper removed), Java 17+ runtime, `appuser` (UID 1000), native `/etc/confluent/docker/run` entrypoint, and verified multi-arch (`amd64` + `arm64`) manifests with no enterprise license dependency.
- **Kafka 4.2 CLI adjustments:** `scripts/performance-test.sh` adapts to KIP-1147 (`--command-property` on `kafka-producer-perf-test`) and omits the removed `--threads` flag on `kafka-consumer-perf-test` in KRaft mode while preserving legacy 7.5.0 flags in ZooKeeper mode. `scripts/health-check.sh` parses both integer arrays (`[101, 102, 103]`) and Kafka 4.x KIP-853 JSON voter objects (`[{"id": 101, ...}]`) from `kafka-metadata-quorum --bootstrap-controller localhost:9093 describe --status`.
- **Upgrade Policy:** Before Confluent Platform 8.2 Community EOS (`2027-03-04`), upgrade `KRAFT_KAFKA_VERSION` to the current maintained 8.x Community release (e.g., `8.3.x` / `8.4.x`) through the T0–T4 qualification suite.

---

## 4. Baseline Findings Resolution Matrix (K01–K12)

| ID | Original Defect | Implemented Correction | Verification | Status |
|---|---|---|---|---|
| **K01** | Only 1 broker (`kafka-1`) despite `RF=3`, `min.insync.replicas=2` | Implemented 3 dedicated brokers (`kafka-1..3`, node IDs `1..3`) + 3 dedicated controllers (`kafka-controller-1..3`, node IDs `101..103`) | `KC01`, `KC02`, `KC04`, `KC12` | **RESOLVED** |
| **K02** | Controller 2 (`:9094`) and Controller 3 (`:9095`) listeners mismatched quorum voters (`:9093`) | Aligned all 3 controller listeners to `CONTROLLER://0.0.0.0:9093` matching `101@kafka-controller-1:9093,102@kafka-controller-2:9093,103@kafka-controller-3:9093` | `KC05`, `KC06` | **RESOLVED** |
| **K03** | Hard-coded `CLUSTER_ID: 'MkU3OEVBNTcwNTJENDM2Qk'` | Removed hard-coded ID; replaced with `${KRAFT_CLUSTER_ID:-}`, validation ban on example ID, and native `kafka-storage random-uuid` persistent initialization | `KC15`, `KU09`, `KU10`, `T0.6` | **RESOLVED** |
| **K04** | Incomplete dedicated controller configuration | Added explicit `KAFKA_LISTENER_SECURITY_PROTOCOL_MAP`, `KAFKA_INTER_BROKER_LISTENER_NAME`, `KAFKA_LOG_DIRS`, `KAFKA_METADATA_LOG_DIR`, healthcheck, ulimits, and role isolation | `KC01`, `KC06`, `KC07` | **RESOLVED** |
| **K05** | KRaft prototype used `confluentinc/cp-kafka:7.5.0` | Pinned `confluentinc/cp-kafka:${KRAFT_KAFKA_VERSION:-8.2.5}` and explicitly banned `7.5.0` / `latest` in KRaft mode | `KC10`, `KU05` | **RESOLVED** |
| **K06** | Fixed `container_name` fields caused project collisions | Removed all `container_name` entries; all services are project-scoped via `COMPOSE_PROJECT_NAME` | `KC15`, `T0.6` | **RESOLVED** |
| **K07** | External advertised listeners hard-coded to `localhost` | Bound `EXTERNAL://${EXTERNAL_KAFKA_<n>_HOST:-localhost}:${EXTERNAL_KAFKA_<n>_PORT:-909<n+1>}` and `KAFKA_EXTERNAL_BIND_ADDRESS` | `KC09` | **RESOLVED** |
| **K08** | Controller (`9093..9095`) and internal broker (`19092`) ports unnecessarily published | Removed all controller and internal broker host port bindings; only external broker and loopback admin JMX/UI/exporter ports are published | `KC08`, `KU19` | **RESOLVED** |
| **K09** | No KRaft quorum startup or strict health qualification | Added bounded 3-controller `wait_for_kraft_quorum` in `start-cluster.sh` and strict `controller_quorum` + broker + partition qualification in `health-check.sh` | `KU15`–`KU18`, `KU22`, `KU23` | **RESOLVED** |
| **K10** | Fixed `8G` heap bypassed PR01 resource profiles | Bound `KAFKA_HEAP_SIZE`/`KAFKA_MEMORY_LIMIT`/`KAFKA_CPU_LIMIT` and `KRAFT_CONTROLLER_{HEAP_SIZE,MEMORY_LIMIT,CPU_LIMIT}` across all 4 profiles | `KC11`, `KU20` | **RESOLVED** |
| **K11** | No safe storage initialization or persistent cluster identity | Implemented `scripts/lib/kraft-storage.sh` with daemon/project-scoped identity persistence, `O_CREAT\|O_EXCL` init lock, and 7-case pre-start `meta.properties` audit | `KU09`–`KU14` | **RESOLVED** |
| **K12** | KRaft not integrated with PR01 lifecycle, preflight, and safety tools | Extended `runtime.sh`, `compose.sh`, `preflight.sh`, `start-cluster.sh`, `health-check.sh`, `stop-cluster.sh`, `readiness-probe.sh`, `performance-test.sh`, `Makefile` | `KU01`–`KU24`, `T0.5` | **RESOLVED** |

---

## 5. Work Package Implementation Matrix (WP02.1–WP02.10)

| Work Package | Files Changed / Added | Verification |
|---|---|---|
| **WP02.1** — Distribution & Version Qualification | `docker-compose.kraft.yml`, `.env.example`, `.env`, `scripts/lib/runtime.sh`, `docs/engineering/kiq/KIQ_PR02_ARCHITECTURE.md` | `KC10`, `KU05`, Docker Hub multi-arch manifest inspection |
| **WP02.2** — Dedicated Controller & Broker Topology | `docker-compose.kraft.yml` | `KC01`–`KC15`, `T0.5`, `T0.6` |
| **WP02.3** — Mode-Aware Config & Runtime Context | `scripts/lib/runtime.sh`, `scripts/compose.sh`, `.env.example`, `.env`, `Makefile` | `KU01`–`KU08`, `CT01`–`CT12`, `KC01`–`KC15` |
| **WP02.4** — Persistent Cluster Identity & Storage Safety | `scripts/lib/kraft-storage.sh`, `scripts/start-cluster.sh`, `scripts/stop-cluster.sh` | `KU09`–`KU14` |
| **WP02.5** — KRaft Startup, Shutdown & Lifecycle | `scripts/start-cluster.sh`, `scripts/stop-cluster.sh`, `scripts/compose.sh`, `Makefile` | `KU17`, `KU18`, `KU21` |
| **WP02.6** — Metadata Quorum & Broker Health | `scripts/health-check.sh` | `KU15`, `KU16`, `KU22`, `KU23` |
| **WP02.7** — Client Connectivity & Data-Path / Transactions | `scripts/readiness-probe.sh`, `scripts/performance-test.sh`, `tests/fixtures/KraftTxProbe.java` | `KU24`, `KN01`–`KN05` (runner ready; live blocked by disk) |
| **WP02.8** — Resource Profiles & Preflight | `config/profiles/*.env`, `scripts/preflight.sh` | `KC11`, `KU19`, `KU20` |
| **WP02.9** — Legacy Compatibility & Data Safety | `scripts/lib/runtime.sh`, `scripts/stop-cluster.sh` (`docker-compose.yml` untouched) | `T0.6`, `CT01`–`CT12`, `UT01`–`UT24`, `RF_R01`–`RF3_F03`, `KU01`, `KU07`, `KU08`, `KU21` |
| **WP02.10** — Tests, Qualification & Documentation | `tests/run_static.sh`, `tests/unit/run_kraft_unit_tests.sh`, `tests/configuration/test_kraft_effective_config.py`, `tests/integration/run_kraft_integration_tests.sh`, `README.md`, `docs/engineering/kiq/KIQ_PR02_*.md` | `make test-local` (`T0`, `T1`, `T2`) + clean-shell `T3`/`T4`/`T5` |

---

## 6. Before / After Architecture & Configuration Contract

- **Before (PR01 baseline):** Single ZooKeeper runtime (`docker-compose.yml`, Confluent `7.5.0`, 3 ZK + 3 brokers, 9 volumes); `docker-compose.kraft.yml` was an unintegrated, broken 1-broker prototype (`K01`–`K12`).
- **After (PR02):** Dual-mode explicit contract via `KAFKA_RUNTIME=zookeeper|kraft` (omitted defaults to `zookeeper` for 100% PR01 compatibility):
  - `KAFKA_RUNTIME=zookeeper` -> `docker-compose.yml`, default project `kafka-prod-cluster`, `KAFKA_VERSION=7.5.0`, `KAFKA_UI_IMAGE=provectuslabs/kafka-ui:v0.7.2`, default subnet `172.25.0.0/16`, 9 volumes (`zookeeper-1..3-{data,logs}`, `kafka-1..3-data`).
  - `KAFKA_RUNTIME=kraft` -> `docker-compose.kraft.yml`, default project `kafka-kraft-cluster` (`KRAFT_COMPOSE_PROJECT_NAME`), `KRAFT_KAFKA_VERSION=8.2.5`, `KRAFT_KAFKA_UI_IMAGE=kafbat/kafka-ui:v1.5.1`, default subnet `172.26.0.0/16` (`KRAFT_SUBNET`), 6 volumes (`kraft-controller-1..3-metadata`, `kraft-broker-1..3-data`), controller resources (`KRAFT_CONTROLLER_{HEAP_SIZE,MEMORY_LIMIT,CPU_LIMIT}`), quorum thresholds (`KRAFT_QUORUM_MAX_LAG=100`, `KRAFT_QUORUM_MAX_LAG_TIME_MS=10000`), startup timeout (`KRAFT_CONTROLLER_STARTUP_TIMEOUT_SECONDS=120`).
  - Precedence remains strictly deterministic: `Shell > ENV_FILE > PROFILE > .env > Compose defaults`, with explicit allowlist enforcement (`KIQ_SUPPORTED_CONFIG_KEYS`) and fail-closed rejection of conflicting `KIQ_COMPOSE_FILE`.

---

## 7. Safety & Compatibility Analysis

- **Zero Legacy Disruption:** `docker-compose.yml` is unmodified (`git diff origin/master -- docker-compose.yml` is empty). Omitting `KAFKA_RUNTIME` preserves exact PR01 defaults, volumes, images, and exit codes.
- **Cross-Mode Isolation:** `kiq_verify_project_identity` rejects foreign-mode containers (`com.kiq.runtime`, `zookeeper-*` vs `kafka-controller-*`, config-file mismatch), foreign-mode persistent volumes (even after `down`), and ZooKeeper operations targeting a project with a persisted KRaft identity record. `down` and `purge` no longer pass `--remove-orphans`.
- **Graceful KRaft Shutdown:** `stop-cluster.sh stop` stops auxiliary services and brokers (`kafka-1..3`) before stopping controllers (`kafka-controller-1..3`).
- **Auto-Format Protection & Guarded Lifecycle (R01–R03, R08–R11):** Both operator-level exclusive lifecycle locking (`scripts/lib/kraft-storage.sh`, shared across `start`/`restart`/`stop`/`down`/`purge` with verified `owner_token` nested re-entrancy and manual stale-lock recovery) and container-level entrypoint gating (`config/kraft/guarded-entrypoint.sh` with fail-closed marker persistence and `KIQ_KRAFT_ALLOW_INITIAL_FORMAT=false` default) ensure `make restart`, automatic container restarts, or missing/damaged metadata can never trigger silent auto-formatting. `scripts/compose.sh` enforces a strict supported-command allowlist before Docker invocation in both modes (blocking `down -v`/`down --volumes`, leading option bypasses, and mutating commands while documenting `exec` as privileged admin access). Ordered KRaft shutdown (`kiq_stop_kraft_ordered`) skips never-started optional auxiliary services and aborts fail-closed on broker or controller stop failures. `purge` verifies persisted KRaft identity ownership **before** any destructive mutation, revalidates ownership prior to volume deletion, and propagates volume, identity, or lock release failures as `PARTIAL PURGE FAILURE`.

---

## 8. Changed Files

- **Topology & Config:** `docker-compose.kraft.yml`, `config/kraft/guarded-entrypoint.sh` (new), `.env.example`, `.env`, `config/profiles/{local-dev,integration,performance,legacy-8g}.env`, `Makefile`
- **Runtime & Lifecycle Scripts:** `scripts/lib/runtime.sh`, `scripts/lib/kraft-storage.sh` (new), `scripts/compose.sh`, `scripts/preflight.sh`, `scripts/start-cluster.sh`, `scripts/health-check.sh`, `scripts/stop-cluster.sh`, `scripts/readiness-probe.sh`, `scripts/performance-test.sh`
- **Automated Tests & Fixtures:** `tests/run_static.sh`, `tests/unit/run_kraft_unit_tests.sh` (new), `tests/unit/run_kraft_review_fix_tests.sh` (new), `tests/unit/run_kraft_review_fix02_tests.sh` (new), `tests/configuration/test_kraft_effective_config.py` (new), `tests/fixtures/KraftTxProbe.java` (new), `tests/integration/run_kraft_integration_tests.sh` (new)
- **Documentation & Reports:** `README.md`, `docs/engineering/kiq/KIQ_PR02_ARCHITECTURE.md` (new), `docs/engineering/kiq/KIQ_PR02_IMPLEMENTATION_REPORT.md` (new), `docs/engineering/kiq/KIQ_PR02_QUALIFICATION_REPORT.md` (new), `docs/engineering/kiq/KIQ_PR02_REVIEW_FIX_REPORT.md` (new), `docs/engineering/kiq/KIQ_PR02_REVIEW_FIX02_REPORT.md` (new)

---

## 9. Remaining Limitations & Deferred Scope

- Live Docker runtime qualification (`KI01`–`KI20`, `KN01`–`KN05`) and legacy runtime qualification (`IT01`–`IT17`, `NET01`–`NET04`) require an authorized Docker host/VM with >= 20 GiB free Docker volume storage and a second client VM for `KN03`/`NET03`.
- Static 3-voter quorum is fixed for PR02; dynamic controller membership administration, TLS/SASL/ACL security & environment isolation (PR03), observability stack (PR04), admin toolkit (PR05), continuous workload engine (PR06), fault injection/chaos (PR07–PR09), performance qualification (PR10), and DR runbooks (PR11–PR12) remain intentionally deferred.
