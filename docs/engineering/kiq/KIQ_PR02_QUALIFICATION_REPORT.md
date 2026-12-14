# KIQ-PR02 Qualification Report — Modern Kafka & KRaft Architecture

## 1. Test Environment

- **Execution Timestamp (UTC):** `2026-12-14T18:16:31Z` (KRaft `--core-only` integration gate), `2026-12-14T18:16:45Z` (separate legacy integration gate), `2026-12-14T20:00:30Z` (full 185-test unit, 27-test config, and 21-script static verification after Final Lifecycle Boundary Closure `F01`–`F02`)
- **Host OS & CPU Architecture:** macOS (`Darwin 25.5.0`, `arm64`)
- **Docker Engine:** Client `29.1.3` (`darwin/arm64`) / Server Docker Desktop `4.70.0` Engine `29.4.0` (`linux/arm64`, 8 CPUs, `11948 MiB` RAM, driver `overlay2`)
- **Docker Compose:** Plugin `v5.1.2` (`docker compose`)
- **Docker Context & Daemon Identity:** Context `desktop-linux`, stable daemon ID `243fa5fd-b898-4984-a91e-9ee8586d7a07`
- **KRaft Test Project Identity:** `kiq-pr02-it-20261214181631-66963-5e1a455d` (`local-dev`, core-only, subnet `172.30.0.0/16`)
- **Legacy Test Project Identity:** `kiq-pr01-it-20261214181644-71383-a479fd3a` (`local-dev`, subnet `172.29.0.0/16`)

---

## 2. Verified Kafka Images & Resolved Digests

| Runtime | Image Tag | Multi-Arch Manifest Digest | `linux/amd64` Digest | `linux/arm64` Digest |
|---|---|---|---|---|
| **KRaft (PR02)** | `confluentinc/cp-kafka:8.2.5` (Apache Kafka `4.2`, Java 17+, UBI 9, build `8.2.5-3-ubi9`) | `sha256:6b896a7b795f72f117247be497bead09c5b13878ca87949ec6dfa2eff23fbf68` | `sha256:67e4ec21a6e04d3863a10d24f732e402aed3a5a90ec57dbb925dce35a7afc008` | `sha256:87ca110eb382522f92f2ea7741deb6dd1603ac779479d3acb60bd2cd7c533948` |
| **KRaft Aux UI** | `kafbat/kafka-ui:v1.5.1` | `sha256:c0585fdfed6a9b8adedc3b0965113d4a84f292d61e58a2c7dcc603394defb7d1` | Supported (`amd64`) | Supported (`arm64`) |
| **Legacy (PR01)** | `confluentinc/cp-kafka:7.5.0` & `confluentinc/cp-zookeeper:7.5.0` | Cached locally (`arm64`) | Supported (`amd64`) | Supported (`arm64`) |
| **Shared Aux** | `bitnamilegacy/jmx-exporter:1.4.0` | Cached locally (`arm64`) | Supported (`amd64`) | Supported (`arm64`) |

---

## 3. Test Execution Summary

| Test Tier | Suite | Passed | Failed | Blocked | Not Run | Skipped | Exit Code |
|---|---|---:|---:|---:|---:|---:|---:|
| **T0** Static | `make test-static` (`T0.1`–`T0.7`) | 6 | 0 | 1 | 0 | 0 | `0` (`T0.7` ShellCheck unavailable) |
| **T1** Unit (PR01 Regression) | `run_unit_tests.sh` (`UT01`–`UT24`) | 24 | 0 | 0 | 0 | 0 | `0` |
| **T1** Unit (PR01 Review Fix 1) | `run_review_fix_tests.sh` (`RF_R01`–`RF_R09`) | 42 | 0 | 0 | 0 | 0 | `0` |
| **T1** Unit (PR01 Review Fix 2 + Closure) | `run_review_fix02_tests.sh` (`RF2_R10`–`RF3_F03`) | 32 | 0 | 0 | 0 | 0 | `0` |
| **T1** Unit (PR02 KRaft) | `run_kraft_unit_tests.sh` (`KU01`–`KU24`) | 24 | 0 | 0 | 0 | 0 | `0` |
| **T1** Unit (PR02 Review Fix 1) | `run_kraft_review_fix_tests.sh` (`KRF_R01`–`KRF_R08`) | 36 | 0 | 0 | 0 | 0 | `0` |
| **T1** Unit (PR02 Review Fix 2 + Closure) | `run_kraft_review_fix02_tests.sh` (`KRF2_R09`–`KRF2_R12`, `KRF2_F01`–`KRF2_F02`) | 27 | 0 | 0 | 0 | 0 | `0` |
| **T2** Effective Config (Legacy) | `test_effective_config.py` (`CT01`–`CT12`) | 12 | 0 | 0 | 0 | 0 | `0` |
| **T2** Effective Config (KRaft) | `test_kraft_effective_config.py` (`KC01`–`KC15`) | 15 | 0 | 0 | 0 | 0 | `0` |
| **T3/T4** Live KRaft Runtime & Connectivity | `run_kraft_integration_tests.sh` (`KI01`–`KI20`, `KN01`–`KN05`) | 0 | 0 | 25 | 0 | 0 | `3` (`QUALIFICATION_PENDING`) |
| **T5** Live Legacy Runtime & Connectivity | `run_integration_tests.sh` (`IT01`–`IT17`, `NET01`–`NET04`) | 0 | 0 | 21 | 0 | 0 | `3` (`QUALIFICATION_PENDING`) |

**Mocked Unit Total (`T1`):** `185 PASS`, `0 FAIL`. **Effective Config Total (`T2`):** `27 PASS`, `0 FAIL`. Mocked unit results are never counted as live Kafka runtime evidence.

---

## 4. Live Runtime & Environmental Evidence (Sanitized)

### A. Live Clean-Shell KRaft Integration Gate (`make test-integration-kraft`, `--core-only`)

```text
Runtime Mode:    kraft
Project:         kiq-pr02-it-20261214181631-66963-5e1a455d
Kafka Image:     confluentinc/cp-kafka:8.2.5
Profile:         local-dev (broker=1G/2G/2.0, controller=512M/1G/1.0)
[PASS]    config_contract: Runtime=kraft, Kafka=8.2.5, BrokerHeap/Mem=1G/2G, ControllerHeap/Mem=512M/1G
[PASS]    docker_daemon: Connected (topology=docker_desktop, context=desktop-linux, arch=aarch64, cpus=8, driver=overlay2)
[PASS]    compose_cli: Using modern 'docker compose' (5.1.2)
[PASS]    compose_config: Effective Compose configuration valid (docker-compose.kraft.yml)
[PASS]    project_identity: Project ownership verified
[PASS]    cpu_architecture: Docker daemon architecture 'aarch64' is supported by pinned multi-arch images
[PASS]    memory_budget: Docker daemon RAM=11948 MiB; total JVM heap=4608 MiB; total container limits=9216 MiB (3x brokers + 3x KRaft controllers (core-only))
[WARNING] required_images: Image(s) not cached locally (verified pullable): confluentinc/cp-kafka:8.2.5
[WARNING] auxiliary_images: Optional auxiliary image(s) not cached locally (skipped in --core-only mode): kafbat/kafka-ui:v1.5.1
[UNKNOWN] docker_storage: Mandatory precondition blocked: authoritative Docker daemon volume storage could not be verified (cp-kafka:8.2.5 not cached locally)
[PASS]    host_ports: All 6 configured host ports (kraft mode) are available
[PASS]    docker_network: Network subnet 172.30.0.0/16 has no overlapping CIDR conflicts
[PASS]    security_boundary: Conservative loopback bind addresses active (127.0.0.1)
Preflight Summary: verdict=BLOCKED (runtime=kraft, core_only=true, topology=docker_desktop, pass=10, warning=2, unknown=1, mandatory_unknown=1, fatal=0)
PASS=0 FAIL=0 BLOCKED=25 NOT_RUN=0 SKIPPED=0
Verdict: QUALIFICATION_PENDING (exit=3)
```

### B. Separate Live Clean-Shell Legacy Regression Gate (`make test-integration-legacy`)

```text
Project:         kiq-pr01-it-20261214181644-71383-a479fd3a
[PASS]    config_contract: Runtime=zookeeper, Profile=local-dev, Kafka=7.5.0, Heap=1G, MemLimit=2G
[PASS]    memory_budget: Docker daemon RAM=11948 MiB; total JVM heap=3840 MiB; total container limits=8448 MiB (3x brokers + 3x ZooKeeper + aux)
[PASS]    required_images: All 4 pinned required images (zookeeper mode) are cached locally
[FATAL]   docker_storage: Insufficient Docker storage on Docker daemon volume filesystem: 0 MiB (0 GiB) available to broker user (hard floor: 2 GiB)
[PASS]    host_ports: All 11 configured host ports (zookeeper mode) are available
Preflight Summary: verdict=FATAL (runtime=zookeeper, core_only=false, topology=docker_desktop, pass=11, warning=0, unknown=0, mandatory_unknown=0, fatal=1)
PASS=0 FAIL=0 BLOCKED=21 NOT_RUN=0 SKIPPED=0
Verdict: QUALIFICATION_PENDING (exit=3)
```

### C. Live Quorum, Broker, Transactional, Persistence, Recovery & External VM Evidence

- **Controller Quorum (`KI02`), Broker Registration (`KI03`), Transactional `read_committed` (`KI11`/`KI12` via `tests/fixtures/KraftTxProbe.java`), Persistence (`KI07`–`KI10`), Outage/Recovery (`KI13`–`KI16`), Connectivity (`KN01`–`KN05`):** All automated test paths are implemented and ready in `tests/integration/run_kraft_integration_tests.sh`, and their control-flow/parsing contracts are unit-tested (`KU09`–`KU24`), but live container execution is **BLOCKED** on this workstation due to Docker Desktop VM `/dev/vda1` having `0 MiB` free (and no second remote VM for `KN03`/`NET03`). Unrelated Docker images/volumes/cache on the workstation were strictly preserved untouched.

---

## 5. Acceptance Criteria Traceability (AC02-01 through AC02-38)

| AC ID | Requirement | Implementation Verification | Live Verification | Overall Status | Evidence |
|---|---|---|---|---|---|
| AC02-01 | Actual starting master SHA verified | PASS (`6aad04bd9ed7fc255563ed4ccf7066a0d4003d95`) | N/A | **PASS** | `git rev-parse origin/master` |
| AC02-02 | Maintained Kafka image version selected and pinned | PASS (`confluentinc/cp-kafka:8.2.5`) | PASS (registry digest verified) | **PASS** | `KC10`, `KU05`, Docker Hub API |
| AC02-03 | Version, image architecture, lifecycle, and CLI matrix documented | PASS | N/A | **PASS** | `KIQ_PR02_ARCHITECTURE.md`, `KIQ_PR02_IMPLEMENTATION_REPORT.md` |
| AC02-04 | Three dedicated controllers configured correctly | PASS | N/A (config) | **PASS** | `KC01`, `KC06`, `KC07` |
| AC02-05 | Three dedicated brokers configured correctly | PASS | N/A (config) | **PASS** | `KC02`, `KC07`, `KC09` |
| AC02-06 | All six node identities unique | PASS (`101,102,103,1,2,3`) | N/A (config) | **PASS** | `KC04` |
| AC02-07 | Quorum voter definitions match actual listeners | PASS | N/A (config) | **PASS** | `KC05`, `KC06` |
| AC02-08 | KRaft runtime contains no ZooKeeper dependencies | PASS | PASS (preflight excludes ZK) | **PASS** | `KC03`, `KC14`, `KU19` |
| AC02-09 | Mode selection is explicit, deterministic, and validated | PASS | N/A | **PASS** | `KU01`–`KU06`, `T0.5` |
| AC02-10 | Existing default legacy behavior preserved | PASS | PASS (legacy preflight unchanged) | **PASS** | `T0.6`, `CT01`–`CT12`, `98/98` PR01 unit tests, `KU01` |
| AC02-11 | Legacy and KRaft persistent storage are independent | PASS | N/A | **PASS** | `KC13`, `KU06` |
| AC02-12 | Cross-mode project and volume collisions fail closed | PASS | N/A | **PASS** | `KU07`, `KU08`, `KU21`, `KRF_R03_3`, `KRF_R07_1`, `KRF2_F01_1`, `KRF2_F01_2` |
| AC02-13 | One consistent Cluster ID established across all six nodes | PASS (`KU09`, `KRF_R02_6`) | **BLOCKED** (`KI01`/`KI02`) | **BLOCKED** | Docker VM storage exhausted |
| AC02-14 | Persistent Cluster ID survives restart and recreation | PASS (`KU10`, `KRF_R01_1`, `KRF_R07_1`) | **BLOCKED** (`KI07`–`KI09`) | **BLOCKED** | Docker VM storage exhausted |
| AC02-15 | Wrong node or cluster identity rejected before unsafe formatting | PASS (`KU11`, `KU12`, `KRF_R01_2`–`KRF_R01_6`, `KRF2_R11_1`–`KRF2_R11_2`) | N/A (storage + entrypoint guard) | **PASS** | `scripts/lib/kraft-storage.sh`, `config/kraft/guarded-entrypoint.sh`, `KU11`, `KU12`, `KRF_R01_*`, `KRF2_R11_*` |
| AC02-16 | Ambiguous storage cannot trigger automatic destructive recovery | PASS (`KU13`, `KU14`, `KRF_R02_1`–`KRF_R02_5`, `KRF_R03_1`–`KRF_R03_4`, `KRF2_R10_1`–`KRF2_R10_8`) | N/A (storage + lock guard) | **PASS** | `scripts/lib/kraft-storage.sh`, `KU13`, `KU14`, `KRF_R02_*`, `KRF_R03_*`, `KRF2_R10_*` |
| AC02-17 | Real three-controller metadata quorum verified | PASS (`KU22`, `KRF_R04_9`) | **BLOCKED** (`KI02`) | **BLOCKED** | Docker VM storage exhausted |
| AC02-18 | Real three-broker registration verified | PASS (`KU22`, `KRF_R04_9`) | **BLOCKED** (`KI03`) | **BLOCKED** | Docker VM storage exhausted |
| AC02-19 | Strict KRaft health correctly reports control and data planes | PASS (`KU22`, `KRF_R04_9`) | **BLOCKED** (`KI04`) | **BLOCKED** | Docker VM storage exhausted |
| AC02-20 | Failed quorum or broker diagnostics cannot report HEALTHY | PASS (`KU15`, `KU16`, `KU23`, `KRF_R04_1`–`KRF_R04_8`) | N/A (negative guards) | **PASS** | `scripts/health-check.sh`, `KU15`, `KU16`, `KU23`, `KRF_R04_*` |
| AC02-21 | RF=3 and min ISR=2 durability settings preserved | PASS (`KC12`, `CT11`) | N/A (config) | **PASS** | `docker-compose.kraft.yml`, `KC12`, `CT11` |
| AC02-22 | Real produce/consume and safe readiness cleanup pass | PASS (`KU24`) | **BLOCKED** (`KI05`, `KI18`) | **BLOCKED** | Docker VM storage exhausted |
| AC02-23 | Committed and aborted transaction behavior verified | PASS (`KraftTxProbe.java`, `KRF_R06_1`, `KRF_R07_1`) | **BLOCKED** (`KI11`, `KI12`) | **BLOCKED** | Docker VM storage exhausted |
| AC02-24 | Topic metadata, offsets, and data survive lifecycle operations | PASS (`KRF_R07_1`, `KRF2_R12_1`–`KRF2_R12_5`) | **BLOCKED** (`KI08`–`KI10`) | **BLOCKED** | Docker VM storage exhausted |
| AC02-25 | Minimal broker outage and recovery qualification passes | PASS (`KRF_R07_1`) | **BLOCKED** (`KI13`, `KI14`) | **BLOCKED** | Docker VM storage exhausted |
| AC02-26 | Minimal controller outage and recovery qualification passes | PASS (`KU16`, `KRF_R07_1`) | **BLOCKED** (`KI15`, `KI16`) | **BLOCKED** | Docker VM storage exhausted |
| AC02-27 | Internal and host-client connectivity pass | PASS (`KRF_R07_1`) | **BLOCKED** (`KN01`, `KN02`) | **BLOCKED** | Docker VM storage exhausted |
| AC02-28 | Independent VM connectivity verified or explicitly BLOCKED | PASS (explicitly `BLOCKED`) | **BLOCKED** (`KN03`) | **BLOCKED** | No second remote VM available |
| AC02-29 | Effective controller and broker resource configuration verified | PASS (`KC11`, `KU20`, `KRF_R07_1`) | **BLOCKED** (`KI17`) | **BLOCKED** | Live container `docker inspect` blocked by disk |
| AC02-30 | Preflight preserves authoritative storage and identity safeguards | PASS (`KU19`, `KU20`, `RF3_F02_1`, `KRF_R05_1`–`KRF_R05_5`) | PASS (live `--core-only` preflight blocked safely) | **PASS** | Clean-shell KRaft & legacy preflight runs |
| AC02-31 | Guarded purge cannot delete other-mode or unrelated resources | PASS (`KU21`, `KRF_R08_1`–`KRF_R08_4`, `KRF2_R09_1`–`KRF2_R09_3`, `KRF2_R10_1`–`KRF2_R10_8`, `KRF_R07_1`) | **BLOCKED** (`KI19`, `KI20`) | **BLOCKED** | Live disposable KRaft purge blocked by disk |
| AC02-32 | Existing PR01 static/unit/configuration regressions pass | PASS | N/A | **PASS** | `T0` (6/6+1 blocked), `98/98` unit, `12/12` config |
| AC02-33 | New KRaft static/unit/configuration tests pass | PASS | N/A | **PASS** | `T0` (21 scripts), `24/24` (`KU01`–`KU24`), `36/36` (`KRF_R01`–`KRF_R08`), `27/27` (`KRF2_R09`–`KRF2_R12`, `KRF2_F01`–`KRF2_F02`), `15/15` (`KC01`–`KC15`) |
| AC02-34 | Real runtime test results and blockers accurately recorded | PASS | PASS (exit `3` recorded) | **PASS** | Section 4A & 6 |
| AC02-35 | Legacy runtime qualification tracked independently | PASS | PASS (exit `3` recorded) | **PASS** | Section 4B; PR01 reports preserved untouched |
| AC02-36 | Documentation and operator commands match actual implementation | PASS | N/A | **PASS** | `README.md`, `Makefile`, `KIQ_PR02_*.md` |
| AC02-37 | PR03–PR12 remain outside scope | PASS | N/A | **PASS** | Diff audit confirms PR02 scope only |
| AC02-38 | Changes committed and pushed only to authorized feature branch | PASS | PASS (`origin/feature/modern-kraft-runtime`) | **PASS** | Git verification |

**Exact AC02 Totals:** `PASS=24`, `BLOCKED=14`, `FAIL=0`, `NOT_RUN=0`, `SKIPPED=0` (Total = `38`).

---

## 6. Exact Reproduction Commands & Exit Codes

```bash
git diff --check                                                                          # exit 0
KAFKA_RUNTIME=zookeeper make validate                                                     # exit 0
KAFKA_RUNTIME=kraft make validate                                                         # exit 0
make test-static                                                                          # exit 0 (6 PASS, 1 BLOCKED shellcheck)
make test-unit                                                                            # exit 0 (185/185 PASS)
make test-config                                                                          # exit 0 (27/27 PASS)
env -i PATH="$PATH" HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}" ./tests/integration/run_kraft_integration_tests.sh   # exit 3 (BLOCKED=25)
env -i PATH="$PATH" HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}" ./tests/integration/run_integration_tests.sh         # exit 3 (BLOCKED=21)
```

---

## 7. Final Verdict

**`KIQ_PR02_IMPLEMENTED_QUALIFICATION_PENDING`**

Implementation of all KIQ-PR02 work packages (`WP02.1`–`WP02.10`), baseline defect corrections (`K01`–`K12`), independent review remediation rounds (`KIQ-PR02-FIX01`: `R01`–`R08`; `KIQ-PR02-FIX02`: `R09`–`R12`; Final Lifecycle Boundary Closure: `F01`–`F02`), static validation (`T0`: 6/6 PASS + 1 blocked `shellcheck`, `21` scripts), full unit regression (`T1`: `185/185` PASS — `98` PR01 + `24` KRaft + `36` PR02 FIX01 + `27` PR02 FIX02/Closure), and effective Compose configuration verification (`T2`: `27/27` PASS — `12` legacy + `15` KRaft) is complete with zero failures. Live Docker runtime qualification (`KI01`–`KI20`, `KN01`–`KN05`) and separate legacy live qualification (`IT01`–`IT17`, `NET01`–`NET04`) remain explicitly **BLOCKED** pending an authorized Docker host/VM with available volume storage (>= 20 GiB free) and an independent client VM for `KN03`/`NET03`.
