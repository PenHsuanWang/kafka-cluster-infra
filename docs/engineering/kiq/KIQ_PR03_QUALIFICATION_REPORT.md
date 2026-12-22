# KIQ-PR03 Qualification Report — Environment Isolation & Security

## 1. Qualification Verdict

| Dimension | Verdict |
|---|---|
| **Overall PR03 Qualification Verdict** | **`KIQ_PR03_IMPLEMENTED_QUALIFICATION_PENDING`** |
| **Static, Unit & Effective Configuration (T0–T2)** | **PASS** (`T0`: 6 PASS / 0 FAIL / 1 BLOCKED [`shellcheck`]; `T1`: **307 PASS / 0 FAIL**; `T2`: **43 PASS / 0 FAIL**) |
| **Live Dual-Environment Isolation (T3: `EI01`–`EI10`)** | **BLOCKED** (`0 PASS / 0 FAIL / 10 BLOCKED`, direct script `exit 3` / `make` wrapper `exit 2`, `CLEANUP_FAILED=false`) |
| **Live Security Qualification (T4: `ES01`–`ES18`)** | **BLOCKED** (`0 PASS / 0 FAIL / 18 BLOCKED`, direct script `exit 3` / `make` wrapper `exit 2`, `CLEANUP_FAILED=false`) |
| **Inherited Live KRaft & Legacy Regression (T5: `KI`, `KN`, `IT`, `NET`)** | **BLOCKED** (`KI+KN`: `25 BLOCKED`, direct script `exit 3`; `IT+NET`: `21 BLOCKED`, direct script `exit 3`) |
| **Remote Independent VM TLS Connectivity (T6 / `AC03-43`)** | **BLOCKED** (No independent remote client VM available; note: `ES15` is transactional authorization, not remote VM connectivity) |

> **Truthful Evidence Policy (R09):** Mocked unit regressions (`T1`), static checks (`T0`), and effective Docker Compose configuration tests (`T2`) verify implementation logic and configuration contracts only. They are **never** substituted for live Kafka runtime, TLS/SCRAM/ACL enforcement, transactional isolation, or independent remote-VM qualification evidence.

---

## 2. Qualification Environment Snapshot

- **Host OS / Architecture:** macOS `Darwin 25.5.0 arm64`
- **Shell / Python / Crypto:** Bash `3.2.57`, Python `3.10.12`, OpenSSL `4.1.0`, `keytool` available
- **Docker Engine / Compose:** Docker Desktop `4.70.0` (Client `29.1.3`, Server `29.4.0`, Compose plugin `v5.1.2`, 8 CPUs, `11948 MiB` RAM, context `desktop-linux`, driver `overlay2`)
- **Unresolved Environmental Blockers (Non-Destructive Inspection):**
  1. **Docker Desktop VM storage exhaustion:** `/var/lib/docker` reports `0 MiB` free to broker UID 1000 (hard floor: `2 GiB`), causing legacy preflight `docker_storage` `FATAL` and blocking `confluentinc/cp-kafka:8.2.5` image pulls.
  2. **Uncached modern Kafka image:** `confluentinc/cp-kafka:8.2.5` is verified pullable but not locally cached, causing KRaft preflight `docker_storage` mandatory `UNKNOWN` (`verdict=BLOCKED`).
  3. **No independent remote client VM:** External VM connectivity (`AC03-43` / `T6` / `NET03` / `KN03`) remains `BLOCKED`.
  4. **ShellCheck unavailable:** `shellcheck` binary is not installed (`T0.7` `BLOCKED`).
- **Safety Compliance:** Zero unrelated Docker resources deleted; zero global Docker prune commands executed; mandatory preflight never bypassed.

---

## 3. Executed Commands & Exact Results

| Tier | Command | Exit Code | PASS | FAIL | BLOCKED | Notes |
|---|---|---:|---:|---:|---:|---|
| **T0** | `git diff --check && make test-static` | `0` | 6 | 0 | 1 | `T0.1`–`T0.6` PASS across 32 scripts & 3 Compose layers; `T0.7` ShellCheck `BLOCKED` |
| **T1 (PR01)** | `./tests/unit/run_unit_tests.sh` | `0` | 24 | 0 | 0 | `UT01`–`UT24` |
| **T1 (PR01-FIX)** | `./tests/unit/run_review_fix_tests.sh` | `0` | 42 | 0 | 0 | `R01`–`R09` |
| **T1 (PR01-FIX02)** | `./tests/unit/run_review_fix02_tests.sh` | `0` | 32 | 0 | 0 | `R10`–`R15` + `F01`–`F03` |
| **T1 (PR02)** | `./tests/unit/run_kraft_unit_tests.sh` | `0` | 24 | 0 | 0 | `KU01`–`KU24` |
| **T1 (PR02-FIX01)** | `./tests/unit/run_kraft_review_fix_tests.sh` | `0` | 36 | 0 | 0 | `KR_R01`–`KR_R08` |
| **T1 (PR02-FIX02)** | `./tests/unit/run_kraft_review_fix02_tests.sh` | `0` | 27 | 0 | 0 | `KRF2_R09`–`R12`, `F01`–`F02` (`D01`, `D02` verified) |
| **T1 (PR03)** | `./tests/unit/run_pr03_unit_tests.sh` | `0` | 30 | 0 | 0 | `EU01`–`EU30` (upgraded stateful `EU25`) |
| **T1 (PR03-FIX01)** | `./tests/unit/run_pr03_review_fix_tests.sh` | `0` | 45 | 0 | 0 | `PR3F_R01_1`–`PR3F_R08_3` |
| **T1 (PR03-FIX02)** | `./tests/unit/run_pr03_review_fix02_tests.sh` | `0` | 32 | 0 | 0 | `PR3F2_R10_1`–`PR3F2_R15_5` cross-component suite |
| **T1 (PR03-Final)** | `./tests/unit/run_pr03_final_closure_tests.sh` | `0` | 15 | 0 | 0 | `PR3F3_F01_1`–`PR3F3_F03_5` (aggregate `make test-unit`: **307 PASS, 0 FAIL**) |
| **T2 (All)** | `make test-config` | `0` | 43 | 0 | 0 | `CT01`–`CT12` (12) + `KC01`–`KC15` (15) + `EC01`–`EC16` (16, including R02 SSL mapping & super-users) |
| **Validate** | `KAFKA_RUNTIME=zookeeper make validate`, `KAFKA_RUNTIME=kraft make validate`, `ENVIRONMENT=integration make validate`, `ENVIRONMENT=resilience-lab make validate` | `0` | 4 | 0 | 0 | Effective Compose rendering valid across all 4 modes/environments |
| **T3 (Live Isolation)** | `env -i PATH="$PATH" HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}" ./tests/integration/run_pr03_isolation_tests.sh` | `3` *(make: `2`)* | 0 | 0 | 10 | `EI01`–`EI10` `BLOCKED` at preflight (`verdict=BLOCKED`, `CLEANUP_FAILED=false`) |
| **T4 (Live Security)** | `env -i PATH="$PATH" HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}" ./tests/integration/run_pr03_security_tests.sh` | `3` *(make: `2`)* | 0 | 0 | 18 | `ES01`–`ES18` `BLOCKED` at preflight (`verdict=BLOCKED`, `CLEANUP_FAILED=false`) |
| **T5 (Live KRaft)** | `env -i PATH="$PATH" HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}" ./tests/integration/run_kraft_integration_tests.sh` | `3` *(make: `2`)* | 0 | 0 | 25 | `KI01`–`KI20`, `KN01`–`KN05` `BLOCKED` at preflight |
| **T5 (Live Legacy)** | `env -i PATH="$PATH" HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}" ./tests/integration/run_integration_tests.sh` | `3` *(make: `2`)* | 0 | 0 | 21 | `IT01`–`IT17`, `NET01`–`NET04` `BLOCKED` at preflight (`verdict=FATAL`, `0 MiB` free storage) |

> **Exit Code Convention:** Direct integration scripts return `0` (all mandatory tests pass), `1` (test or cleanup failure), `2` (usage/pre-mutation collision error), or `3` (`QUALIFICATION_PENDING` when mandatory cases remain `BLOCKED`). Running via `make test-integration-*` wraps any nonzero script status (including `3`) into GNU Make's recipe-failure exit code `2`.

### Separate Modern vs Legacy Runtime Qualification Evidence

- **Modern KRaft Secure & Baseline (`EI01`–`EI10`, `ES01`–`ES18`, `KI01`–`KI20`, `KN01`–`KN05`):**
  - Preflight passes `config_contract`, `docker_daemon`, `compose_cli`, `compose_config`, `project_identity`, `cpu_architecture`, `memory_budget` (single cluster `9216 MiB` vs `11948 MiB`), `host_ports` (`3` ports in secure mode, `6` in plaintext core-only), `docker_network`, and `security_boundary`.
  - Fails closed at `docker_storage` (`UNKNOWN` mandatory precondition — `confluentinc/cp-kafka:8.2.5` uncached + `/var/lib/docker` storage exhausted), exiting `3` (`QUALIFICATION_PENDING`) with zero mutations and zero residual manifests.
- **Legacy ZooKeeper (`IT01`–`IT17`, `NET01`–`NET04`):**
  - Preflight confirms all 4 pinned `7.5.0`/aux images are cached locally, then fails closed at `docker_storage` (`FATAL`: `0 MiB` available to broker UID 1000 vs `2 GiB` hard floor), exiting `3` (`QUALIFICATION_PENDING`).
  - Historical PR01 (`19 PASS / 13 BLOCKED / 0 FAIL`) and PR02 (`24 PASS / 14 BLOCKED / 0 FAIL`) verdicts remain preserved verbatim and are never retroactively upgraded.

---

## 4. Original Acceptance Criteria Traceability (`AC03-01`–`AC03-44` — Restored Verbatim, R09)

Every criterion below preserves the **exact original `AC03-01` through `AC03-44` requirement wording** from the KIQ-PR03 specification and separates verification layers explicitly. Any criterion requiring live Kafka runtime, real TLS/SCRAM/ACL protocol execution, live lifecycle persistence, or an independent remote client VM is truthfully marked **`BLOCKED`**.

| ID | Original Requirement | Static (`T0`) | Unit (`T1`) | Effective Config (`T2`) | Live Kafka (`T3`–`T5`) | Remote VM (`T6`) | Status |
|---|---|---|---|---|---|---|---|
| **AC03-01** | Actual master baseline verified | `T0.1`–`T0.6`, `origin/master` = `24ed0046` | — | — | — | — | **PASS** |
| **AC03-02** | Explicit environment-purpose configuration | `T0.5` | `EU01`–`EU03` | `EC01` | — | — | **PASS** |
| **AC03-03** | Runtime/resource/environment/security axes remain distinct | — | `EU02` | `EC01`, `EC16` | — | — | **PASS** |
| **AC03-04** | Invalid combinations fail before mutation | — | `EU03`, `EU04`, `PR3F_R03_1`–`5` | `EC16` | — | — | **PASS** |
| **AC03-05** | Environment manifest is daemon/project/cluster bound | — | `EU05`–`EU07`, `PR3F_R03_3`, `PR3F_R03_4`, `PR3F2_R13_1`–`5` | — | `EI01` (BLOCKED) | — | **PASS** |
| **AC03-06** | Existing environment cannot be silently relabeled | — | `EU08`, `PR3F_R03_1`, `PR3F_R03_2` | — | `EI10` (BLOCKED) | — | **PASS** |
| **AC03-07** | Persistent identity survives lifecycle operations | — | `EU05`, `PR3F_R03_6` | — | `EI08`, `ES17` (BLOCKED) | — | **BLOCKED** |
| **AC03-08** | Legacy default behavior retained | `T0.5`, `T0.6` (`docker-compose.yml` untouched) | `EU01`, `UT01`–`UT24` | `CT01`–`CT12` | `IT01`–`IT17` (BLOCKED) | — | **BLOCKED** |
| **AC03-09** | Legacy unsupported secure profiles rejected | `T0.5` | `EU04` | `EC16` | — | — | **PASS** |
| **AC03-10** | Multi-project naming avoids global collisions | `T0.6` | `EU09` | `EC01`, `EC05` | `EI04` (BLOCKED) | — | **PASS** |
| **AC03-11** | Independent network ownership verified | — | `EU11`, `PR3F_R03_4` | `EC02` | `EI04` (BLOCKED) | — | **BLOCKED** |
| **AC03-12** | Independent volume ownership verified | — | `EU10`, `EU30` | `EC03` | `EI04`, `EI09` (BLOCKED) | — | **BLOCKED** |
| **AC03-13** | Host port and subnet conflicts detected | — | `EU11`, `EU12`, `PR3F_R03_5` | `EC02`, `EC04` | Preflight `host_ports` & `docker_network` PASS | — | **PASS** |
| **AC03-14** | Two independent Kafka clusters run simultaneously | — | `EU30` (mock) | `EC01`–`EC04` | `EI01`, `EI02`, `EI03` (BLOCKED) | — | **BLOCKED** |
| **AC03-15** | Cross-environment data isolation demonstrated | — | — | — | `EI05`, `EI06` (BLOCKED) | — | **BLOCKED** |
| **AC03-16** | Lab restart does not disrupt integration data path | — | — | — | `EI07` (BLOCKED) | — | **BLOCKED** |
| **AC03-17** | Lab purge preserves integration resources and data | — | `EU30`, `PR3F_R05_3`–`5`, `PR3F_R07_7`, `PR3F2_R10_1`–`2`, `PR3F2_R11_1`–`6` (cross-component mock) | — | `EI09` (BLOCKED) | — | **BLOCKED** |
| **AC03-18** | TLS material generation/import supported | — | `EU19`, `PR3F_R02_1`, `PR3F_R04_5`, `PR3F_R04_6`, `PR3F2_R15_2` | — | `ES01`, `ES03` (BLOCKED) | — | **PASS** |
| **AC03-19** | Invalid certificate and trust material rejected | — | `EU15`–`EU18`, `PR3F_R02_4`, `PR3F_R04_5`, `PR3F_R07_1`–`5`, `PR3F2_R15_1` | — | `ES04`, `ES05` (BLOCKED) | — | **BLOCKED** |
| **AC03-20** | Existing CA and identity preserved across restart | — | `EU19`, `PR3F_R04_1`–`4`, `PR3F_R04_6` | — | `ES17` (BLOCKED) | — | **BLOCKED** |
| **AC03-21** | Secure controller quorum demonstrated | — | `PR3F_R02_1` | `EC06`, `EC07`, `EC12` | `ES01` (BLOCKED) | — | **BLOCKED** |
| **AC03-22** | Secure broker registration demonstrated | — | `PR3F_R02_1` | `EC06`, `EC08`, `EC12` | `ES02` (BLOCKED) | — | **BLOCKED** |
| **AC03-23** | All required secure listeners authenticated and encrypted | — | `PR3F_R02_1` | `EC06`–`EC09`, `EC14`, `EC15` | `ES01`–`ES08` (BLOCKED) | — | **BLOCKED** |
| **AC03-24** | Valid application authentication succeeds | — | `PR3F_R06_1` (mock) | — | `ES06` (BLOCKED) | — | **BLOCKED** |
| **AC03-25** | Invalid/unauthenticated client rejected | — | `EU26`, `PR3F_R06_2` (mock) | `EC14` | `ES07`, `ES08`, `ES17` (BLOCKED) | — | **BLOCKED** |
| **AC03-26** | StandardAuthorizer and deny-by-default policy configured | — | `EU24`, `PR3F_R02_2`, `PR3F_R02_3` | `EC10`, `EC11`, `EC12` | `ES09`–`ES14` (BLOCKED) | — | **PASS** |
| **AC03-27** | Authorized topic production succeeds | — | — | — | `ES09` (BLOCKED) | — | **BLOCKED** |
| **AC03-28** | Unauthorized cross-application write rejected | — | — | — | `ES10` (BLOCKED) | — | **BLOCKED** |
| **AC03-29** | Authorized consumption and group access succeed | — | — | — | `ES11` (BLOCKED) | — | **BLOCKED** |
| **AC03-30** | Unauthorized topic/group access rejected | — | `PR3F_R06_5`, `PR3F_R06_6` (mock) | — | `ES12`, `ES13` (BLOCKED) | — | **BLOCKED** |
| **AC03-31** | Application administrative actions appropriately denied | — | `PR3F_R06_5` (mock) | `EC12` | `ES14` (BLOCKED) | — | **BLOCKED** |
| **AC03-32** | Scoped transactional authorization verified | — | `PR3F_R08_1` (fixture) | — | `ES15` (BLOCKED) | — | **BLOCKED** |
| **AC03-33** | Secure health/readiness/admin tools verified | — | `EU25`, `EU26`, `PR3F_R06_1`–`7`, `PR3F2_R12_1`–`8`, `PR3F2_R14_1`–`6`, `PR3F3_F01_1`–`5`, `PR3F3_F02_1`–`5` (mock) | `EC15` | `ES16` (BLOCKED) | — | **BLOCKED** |
| **AC03-34** | Secret material protected and absent from tracked artifacts | `T0.6` | `EU20`–`EU22`, `PR3F_R07_6`, `PR3F_R07_7`, `PR3F2_R15_3`–`5`, `PR3F3_F03_1`–`5` | `EC13` | — | — | **PASS** |
| **AC03-35** | Redacted evidence preserves diagnostic usefulness | — | `EU23`, `PR3F_R06_7` | — | — | — | **PASS** |
| **AC03-36** | Lab admission denies non-lab environments | — | `EU27`, `EU29`, `PR3F_R01_1`–`5` | — | `ES18` (BLOCKED) | — | **PASS** |
| **AC03-37** | Verified lab admission policy succeeds | — | `EU28`, `PR3F_R01_6` (mock live query) | — | `ES18` (BLOCKED) | — | **BLOCKED** |
| **AC03-38** | Existing 185 unit regression cases preserved | — | `T1` (`98 + 87 = 185/185`) | — | — | — | **PASS** |
| **AC03-39** | Existing 27 configuration cases preserved | — | — | `T2` (`12 + 15 = 27/27`) | — | — | **PASS** |
| **AC03-40** | New regression/configuration cases pass | — | `EU01`–`EU30` (30) + `PR3F` (45) + `PR3F2` (32) + `PR3F3` (15) = `122/122` | `EC01`–`EC16` (`16/16`) | — | — | **PASS** |
| **AC03-41** | D01–D03 follow-up items closed | `T0.1` | `KRF2_F01_1`, `KRF2_F01_2`, `EU13`, `EU14` | — | — | — | **PASS** |
| **AC03-42** | Inherited live runtime obligations accurately tracked | — | — | — | `KI+KN` (25 BLOCKED), `IT+NET` (21 BLOCKED) | — | **BLOCKED** |
| **AC03-43** | Independent secure remote client evidence obtained or explicitly BLOCKED | — | — | — | — | `T6` (BLOCKED) | **BLOCKED** |
| **AC03-44** | Documentation, scope, and Git delivery complete | `T0.1`–`T0.6` | — | — | — | — | **PASS** |

### Revised Acceptance Criteria Tally (`AC03-01`–`AC03-44`)

- **PASS:** `19` (`AC03-01`, `AC03-02`, `AC03-03`, `AC03-04`, `AC03-05`, `AC03-06`, `AC03-09`, `AC03-10`, `AC03-13`, `AC03-18`, `AC03-26`, `AC03-34`, `AC03-35`, `AC03-36`, `AC03-38`, `AC03-39`, `AC03-40`, `AC03-41`, `AC03-44`)
- **BLOCKED:** `25` (`AC03-07`, `AC03-08`, `AC03-11`, `AC03-12`, `AC03-14`, `AC03-15`, `AC03-16`, `AC03-17`, `AC03-19`, `AC03-20`, `AC03-21`, `AC03-22`, `AC03-23`, `AC03-24`, `AC03-25`, `AC03-27`, `AC03-28`, `AC03-29`, `AC03-30`, `AC03-31`, `AC03-32`, `AC03-33`, `AC03-37`, `AC03-42`, `AC03-43`)
- **FAIL:** `0`
- **Total:** `44`

*(Historical PR01 qualification remains `19 PASS / 13 BLOCKED / 0 FAIL` and historical PR02 qualification remains `24 PASS / 14 BLOCKED / 0 FAIL` — neither is overwritten or retroactively upgraded.)*
