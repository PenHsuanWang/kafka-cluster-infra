# KIQ-PR03 Qualification Report — Environment Isolation & Security

## 1. Qualification Verdict

| Dimension | Verdict |
|---|---|
| **Overall PR03 Qualification Verdict** | **`KIQ_PR03_IMPLEMENTED_QUALIFICATION_PENDING`** |
| **Static, Unit & Effective Configuration (T0–T2)** | **PASS** (`T0`: 6 PASS / 0 FAIL / 1 BLOCKED [`shellcheck`]; `T1`: **215 PASS / 0 FAIL**; `T2`: **43 PASS / 0 FAIL**) |
| **Live Dual-Environment Isolation (T3: `EI01`–`EI10`)** | **BLOCKED** (`0 PASS / 0 FAIL / 10 BLOCKED`, `exit 3`) |
| **Live Security Qualification (T4: `ES01`–`ES18`)** | **BLOCKED** (`0 PASS / 0 FAIL / 18 BLOCKED`, `exit 3`) |
| **Inherited Live KRaft & Legacy Regression (T5: `KI`, `KN`, `IT`, `NET`)** | **BLOCKED** (`KI+KN`: `25 BLOCKED`, `exit 3`; `IT+NET`: `21 BLOCKED`, `exit 3`) |
| **Remote Independent VM TLS Connectivity (T6)** | **BLOCKED** (No independent remote client VM available) |

> **Truthful Evidence Policy:** Mocked unit tests (`T1`) and rendered Docker Compose configuration tests (`T2`) verify implementation logic and rendered configuration contracts only — they are **never** counted as live Kafka runtime or TLS/SCRAM/ACL data-path qualification evidence.

---

## 2. Qualification Environment Snapshot

- **Host OS / Architecture:** macOS `Darwin 25.5.0 arm64`
- **Shell / Python / Crypto:** Bash `3.2.57`, Python `3.10.12`, OpenSSL `4.1.0`, `keytool` available
- **Docker Engine / Compose:** Docker Desktop `4.70.0` (Client `29.1.3`, Server `29.4.0`, Compose plugin `v5.1.2`, 8 CPUs, `11948 MiB` RAM, context `desktop-linux`, driver `overlay2`)
- **Active Environment Blockers (Non-Destructive Inspection):**
  1. **Docker Desktop VM storage exhaustion:** `/var/lib/docker` reports `0 MiB` free to broker UID 1000 (hard floor: `2 GiB`), causing legacy preflight `docker_storage` `FATAL` and blocking image pulls for `confluentinc/cp-kafka:8.2.5`.
  2. **Uncached modern Kafka image:** `confluentinc/cp-kafka:8.2.5` is verified pullable but not locally cached, causing KRaft preflight `docker_storage` mandatory `UNKNOWN` (`verdict=BLOCKED`).
  3. **No independent remote client VM:** External VM `SASL_SSL` and legacy `NET03`/`KN03` tests remain `BLOCKED`.
  4. **ShellCheck unavailable:** `shellcheck` binary is not installed (`T0.7` `BLOCKED`).
- **Safety Compliance:** Zero unrelated Docker resources were deleted and zero global Docker prune commands were executed.

---

## 3. Executed Commands & Exact Results

| Tier | Command | Exit Code | PASS | FAIL | BLOCKED | Notes |
|---|---|---:|---:|---:|---:|---|
| **T0** | `git diff --check && make test-static` | `0` | 6 | 0 | 1 | `T0.1`–`T0.6` PASS across 29 scripts & 3 Compose layers; `T0.7` ShellCheck `BLOCKED` |
| **T1 (PR01)** | `./tests/unit/run_unit_tests.sh` | `0` | 24 | 0 | 0 | `UT01`–`UT24` |
| **T1 (PR01-FIX)** | `./tests/unit/run_review_fix_tests.sh` | `0` | 42 | 0 | 0 | `R01`–`R09` regressions |
| **T1 (PR01-FIX02)** | `./tests/unit/run_review_fix02_tests.sh` | `0` | 32 | 0 | 0 | `R10`–`R15` + `F01`–`F03` regressions |
| **T1 (PR02)** | `./tests/unit/run_kraft_unit_tests.sh` | `0` | 24 | 0 | 0 | `KU01`–`KU24` |
| **T1 (PR02-FIX01)** | `./tests/unit/run_kraft_review_fix_tests.sh` | `0` | 36 | 0 | 0 | `KR_R01`–`KR_R08` regressions |
| **T1 (PR02-FIX02)** | `./tests/unit/run_kraft_review_fix02_tests.sh` | `0` | 27 | 0 | 0 | `KRF2_R09`–`R12`, `F01`–`F02` (updated `D01` & `D02` verified) |
| **T1 (PR03)** | `./tests/unit/run_pr03_unit_tests.sh` | `0` | 30 | 0 | 0 | `EU01`–`EU30` (aggregate `make test-unit`: **215 PASS, 0 FAIL**) |
| **T2 (All)** | `make test-config` | `0` | 43 | 0 | 0 | `CT01`–`CT12` (12) + `KC01`–`KC15` (15) + `EC01`–`EC16` (16) |
| **Validate** | `KAFKA_RUNTIME=zookeeper make validate`, `KAFKA_RUNTIME=kraft make validate`, `ENVIRONMENT=integration make validate`, `ENVIRONMENT=resilience-lab make validate` | `0` | 4 | 0 | 0 | Effective Compose rendering valid across all 4 modes/environments |
| **T3 (Live)** | `env -i PATH="$PATH" HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}" ./tests/integration/run_pr03_isolation_tests.sh` | `3` | 0 | 0 | 10 | `EI01`–`EI10` `BLOCKED` at preflight (`verdict=BLOCKED`, mandatory `docker_storage` `UNKNOWN`) |
| **T4 (Live)** | `env -i PATH="$PATH" HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}" ./tests/integration/run_pr03_security_tests.sh` | `3` | 0 | 0 | 18 | `ES01`–`ES18` `BLOCKED` at preflight (`verdict=BLOCKED`, mandatory `docker_storage` `UNKNOWN`) |
| **T5 (Live KRaft)** | `env -i PATH="$PATH" HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}" ./tests/integration/run_kraft_integration_tests.sh` | `3` | 0 | 0 | 25 | `KI01`–`KI20`, `KN01`–`KN05` `BLOCKED` at preflight |
| **T5 (Live Legacy)** | `env -i PATH="$PATH" HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}" ./tests/integration/run_integration_tests.sh` | `3` | 0 | 0 | 21 | `IT01`–`IT17`, `NET01`–`NET04` `BLOCKED` at preflight (`verdict=FATAL`, `0 MiB` free storage) |

### Sanitized Live Preflight Evidence (Excerpts)

- **PR03 Isolation (`EI`) & Security (`ES`) Preflight:**
  - `config_contract`: `PASS` (`Runtime=kraft, Profile=local-dev, Kafka=8.2.5`)
  - `security_boundary`: `PASS` (`Secure KRaft mode active (CONTROLLER:SSL mTLS, INTERNAL/EXTERNAL:SASL_SSL SCRAM-SHA-512, StandardAuthorizer deny-by-default; bind=127.0.0.1)`)
  - `host_ports`: `PASS` (exactly `3` configured external broker host ports; zero unauthenticated JMX ports)
  - `required_images`: `WARNING` (`confluentinc/cp-kafka:8.2.5` not cached locally, verified pullable)
  - `docker_storage`: `UNKNOWN` (mandatory precondition blocked on Docker Desktop `RootDir=/var/lib/docker`)
  - `Preflight Summary`: `verdict=BLOCKED` -> runner exited `3` (`QUALIFICATION_PENDING`) with zero resources created or mutated.
- **Legacy (`IT`) Preflight:**
  - `required_images`: `PASS` (all 4 pinned 7.5.0/aux images cached locally)
  - `docker_storage`: `FATAL` (`0 MiB (0 GiB) available to broker user; hard floor: 2 GiB`)
  - `Preflight Summary`: `verdict=FATAL` -> runner exited `3` (`QUALIFICATION_PENDING`).

---

## 4. Acceptance Criteria Traceability (`AC03-01`–`AC03-44`)

Status legend:
- **`PASS`** — Fully satisfied and verified by automated static, effective-configuration, or unit regression tests (no live Kafka broker required to close the criterion).
- **`BLOCKED`** — Implementation, config, and unit coverage are complete, **but** live Docker runtime / Kafka protocol / dual-cluster / remote-VM execution is required before marking `PASS`.

| AC | Requirement Summary | Static / Unit / Config Evidence | Live Evidence | Status |
|---|---|---|---|---|
| **AC03-01** | `ENVIRONMENT`, `KAFKA_RUNTIME`, `PROFILE`, `KAFKA_SECURITY_MODE` resolve independently & deterministically | `EU01`, `EU02`, `EC01` | — | **PASS** |
| **AC03-02** | Omitted `ENVIRONMENT` preserves exact legacy PR01/PR02 defaults | `EU01`, `CT01`–`CT12` | — | **PASS** |
| **AC03-03** | Unknown/malformed/path-traversal `ENVIRONMENT` rejected fail-closed | `EU03` | — | **PASS** |
| **AC03-04** | Incompatible axis combinations (`zookeeper`+`sasl_ssl`, non-lab `allow_authorized`) rejected before mutation | `EU04`, `EC16` | — | **PASS** |
| **AC03-05** | Persistent non-secret environment manifest created outside Git with required schema fields | `EU05`, `T0.6` | `EI01` (BLOCKED) | **PASS** |
| **AC03-06** | Manifest rejects foreign Docker daemon identity fail-closed | `EU06` | — | **PASS** |
| **AC03-07** | Manifest rejects foreign/mismatched Cluster ID fail-closed | `EU07` | — | **PASS** |
| **AC03-08** | Relabeling `integration` -> `resilience-lab` or downgrading `sasl_ssl` -> `plaintext` rejected | `EU08` | — | **PASS** |
| **AC03-09** | Four non-overlapping reference environments (`local-dev`, `integration`, `resilience-lab`, `performance`) | `EC01`–`EC04` | — | **PASS** |
| **AC03-10** | Zero fixed global `container_name` fields across all runtimes/environments | `EC05`, `T0.6` | — | **PASS** |
| **AC03-11** | Cross-environment project, volume, subnet (CIDR overlap), and port collisions detected fail-closed | `EU09`–`EU12` | — | **PASS** |
| **AC03-12** | Two independent secure KRaft environments (`integration` + `resilience-lab`) run simultaneously on one daemon | `EC01`–`EC04`, `EU30` | `EI01`–`EI03` (BLOCKED) | **BLOCKED** |
| **AC03-13** | Distinct Cluster IDs, networks, volumes, CAs, and credentials across simultaneous clusters | `EC02`–`EC03`, `EU19` | `EI02`, `EI04`, `EI05` (BLOCKED) | **BLOCKED** |
| **AC03-14** | Cross-environment trust/credential isolation (Env A creds/CA rejected by Env B) | — | `EI06`, `EI07` (BLOCKED) | **BLOCKED** |
| **AC03-15** | Destructive purge of one environment preserves sibling environment containers, volumes, manifests & secrets | `EU30` | `EI08`–`EI10` (BLOCKED) | **BLOCKED** |
| **AC03-16** | Per-environment CA and per-node TLS certs/keystores/truststores generated cleanly with SANs | `EU19`, `security-bootstrap.sh` | `ES01` (BLOCKED) | **PASS** |
| **AC03-17** | Existing CA never silently regenerated on repeated bootstrap | `EU19` | `ES01` (BLOCKED) | **PASS** |
| **AC03-18** | Corrupt, expired/expiring, SAN-mismatched, or key-mismatched certificates rejected before start | `EU15`–`EU18` | `ES02` (BLOCKED) | **PASS** |
| **AC03-19** | External certificate import (`--import-dir`) and CA-preserving cert replacement (`--replace-certs`) supported | `security-bootstrap.sh`, `scripts/lib/security.sh` | `ES04` (BLOCKED) | **PASS** |
| **AC03-20** | `CONTROLLER` listener uses `SSL` mTLS (`ssl.client.auth=required`) with `HTTPS` hostname verification and never publishes host port | `EC06`, `KC08` | `ES01`, `ES03` (BLOCKED) | **BLOCKED** |
| **AC03-21** | `INTERNAL` and `EXTERNAL` listeners use `SASL_SSL` (`SCRAM-SHA-512`) with zero `PLAINTEXT` listeners | `EC07`, `EC08`, `EC14` | `ES05`, `ES06` (BLOCKED) | **BLOCKED** |
| **AC03-22** | External advertised hostnames/ports bind consistently in secure mode | `EC09` | `ES05` (BLOCKED) | **BLOCKED** |
| **AC03-23** | Unauthenticated JMX host ports removed and optional unsecured aux services excluded by default in secure mode | `EC14`, `EC15` | `ES16` (BLOCKED) | **PASS** |
| **AC03-24** | TLS hostname verification rejects untrusted CA and wrong SAN on live broker | `EC06`, `EC07` | `ES02`, `ES03` (BLOCKED) | **BLOCKED** |
| **AC03-25** | `StandardAuthorizer` enabled with `allow.everyone.if.no.acl.found=false` on all 6 nodes | `EC10`, `EC11` | `ES09` (BLOCKED) | **PASS** |
| **AC03-26** | Infrastructure-only `super.users`; application & readiness principals never super users | `EC12`, `EU24` | `ES09` (BLOCKED) | **PASS** |
| **AC03-27** | Declarative principal policy rejects overlapping namespaces & privilege escalation | `EU24` | — | **PASS** |
| **AC03-28** | Idempotent SCRAM-SHA-512 & ACL provisioning (never overwrites existing credentials) | `EU25` | `ES06`, `ES09` (BLOCKED) | **PASS** |
| **AC03-29** | Unauthenticated / invalid SCRAM credentials rejected by live broker | — | `ES05`, `ES07` (BLOCKED) | **BLOCKED** |
| **AC03-30** | Revoked SCRAM principal loses access on live broker | `acl-bootstrap.sh --revoke-user` | `ES08` (BLOCKED) | **BLOCKED** |
| **AC03-31** | Authorized `app-a` produce/consume & transactions succeed under `StandardAuthorizer` | — | `ES10`, `ES13` (BLOCKED) | **BLOCKED** |
| **AC03-32** | Cross-namespace ACL isolation (`app-a` denied on `app-b.*`, consumer denied write, producer denied read) | — | `ES11`, `ES12` (BLOCKED) | **BLOCKED** |
| **AC03-33** | Secrets delivered via read-only `/etc/kafka/secrets` mounts; zero inline passwords in Compose or Git | `EC13`, `T0.6` | `ES14` (BLOCKED) | **PASS** |
| **AC03-34** | Missing secret files, permissive file modes (`0644`), symlinks, and path traversal fail closed | `EU20`–`EU22` | — | **PASS** |
| **AC03-35** | Diagnostic redaction strips passwords, JAAS credentials, and PEM private keys | `EU23` | `ES14` (BLOCKED) | **PASS** |
| **AC03-36** | Management tools (`health`, `readiness`, `topics`, `performance`, `quorum`) support `sasl_ssl` and fail closed without downgrading to `PLAINTEXT` | `EU26` | `ES15`, `ES16` (BLOCKED) | **BLOCKED** |
| **AC03-37** | Fail-closed lab admission denies `integration`/`local-dev`/`performance` even with explicit token or `LAB=true` | `EU27` | `ES17` (BLOCKED) | **PASS** |
| **AC03-38** | Lab admission allows only verified `resilience-lab` with matching daemon, Cluster ID, allowlisted op, and explicit operator auth | `EU28`, `EU29` | `ES18` (BLOCKED) | **PASS** |
| **AC03-39** | PR02 follow-ups `D01` (`KRF2_F01_1`), `D02` (`KRF2_F01_2`), and `D03` (185/185 report fix) closed cleanly | `EU13`, `EU14`, `KRF2_F01_1`, `KRF2_F01_2` | — | **PASS** |
| **AC03-40** | All 185 inherited PR01+PR02 unit tests and 27 inherited config tests remain 100% green alongside 30 PR03 unit + 16 PR03 config tests | `T1` (`215/215`), `T2` (`43/43`) | — | **PASS** |
| **AC03-41** | Legacy ZooKeeper `docker-compose.yml` untouched and live legacy regression (`IT01`–`IT17`, `NET01`–`NET04`) executed | `T0.6`, `CT01`–`CT12` | `IT+NET` (21 BLOCKED) | **BLOCKED** |
| **AC03-42** | Live KRaft baseline regression (`KI01`–`KI20`, `KN01`–`KN05`) executed | `KC01`–`KC15`, `KU01`–`KU24` | `KI+KN` (25 BLOCKED) | **BLOCKED** |
| **AC03-43** | Remote independent client VM `SASL_SSL` connectivity verified | — | `T6` (BLOCKED) | **BLOCKED** |
| **AC03-44** | Complete PR03 architecture, implementation, qualification, and GATE-01 reports delivered with truthful status | `docs/engineering/kiq/KIQ_PR03_*.md`, `KIQ_GATE01_QUALIFICATION_REPORT.md` | — | **PASS** |

### Acceptance Criteria Tally (`AC03-01`–`AC03-44`)

- **PASS:** `28`
- **BLOCKED:** `16` (`AC03-12`, `AC03-13`, `AC03-14`, `AC03-15`, `AC03-20`, `AC03-21`, `AC03-22`, `AC03-24`, `AC03-29`, `AC03-30`, `AC03-31`, `AC03-32`, `AC03-36`, `AC03-41`, `AC03-42`, `AC03-43`)
- **FAIL:** `0`
- **Total:** `44`

*(Note: Historical PR01 qualification remains `19 PASS / 13 BLOCKED / 0 FAIL` and historical PR02 qualification remains `24 PASS / 14 BLOCKED / 0 FAIL` — neither is overwritten or retroactively upgraded.)*
