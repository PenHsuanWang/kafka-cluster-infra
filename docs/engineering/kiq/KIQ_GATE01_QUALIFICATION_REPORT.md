# KIQ GATE-01 Qualification Report — Phase I: Infrastructure Foundation

## 1. Gate Decision

| Field | Value |
|---|---|
| **Milestone** | **GATE-01 — Phase I: Infrastructure Foundation** (`KIQ-PR01` + `KIQ-PR02` + `KIQ-PR03`) |
| **Gate Decision** | **`GATE_01_QUALIFICATION_PENDING`** |
| **Release Tag (`v3.0.0-alpha.1`)** | **NOT CREATED** (prohibited until GATE-01 live qualification passes and owner explicitly authorizes release) |
| **Phase II Readiness (`KIQ-PR04`+)** | **Implementation foundation complete; live runtime qualification gate NOT YET PASSED** |

---

## 2. Distinction: Implementation Complete vs Merged vs GATE-01 Qualified

A merged Pull Request or passing mocked unit test suite is **not** live runtime qualification. Phase I tracks three distinct milestones independently:

| Work Package | Implementation & Static/Unit/Config | Git Status | Live Docker Runtime Qualification |
|---|---|---|---|
| **KIQ-PR01** (Runtime & Configuration Hardening) | **PASS** (`98/98` unit, `12/12` config) | Merged to `master` (PR #2) | **BLOCKED** (`IT01`–`IT17`, `NET01`–`NET04`: 21 BLOCKED) |
| **KIQ-PR02** (Modern Kafka & KRaft Architecture) | **PASS** (`87/87` unit, `15/15` config) | Merged to `master` (PR #3, conditional) | **BLOCKED** (`KI01`–`KI20`, `KN01`–`KN05`: 25 BLOCKED) |
| **KIQ-PR03** (Environment Isolation & Security + FIX01/FIX02/Final Closure) | **PASS** (`122/122` unit [`30` + `45` FIX01 + `32` FIX02 + `15` Final Closure], `16/16` config) | Feature branch `feature/environment-isolation-security` | **BLOCKED** (`EI01`–`EI10`: 10 BLOCKED; `ES01`–`ES18`: 18 BLOCKED; `T6` / `AC03-43` Remote VM: BLOCKED) |

**Cumulative Non-Destructive Suite Totals (Current Branch):**
- **T0 Static Validation:** `6 PASS`, `0 FAIL`, `1 BLOCKED` (`T0.7` `shellcheck` unavailable; 32 scripts & 3 Compose layers verified)
- **T1 Unit & Regression:** **`307 PASS`**, `0 FAIL` (`24 + 42 + 32 + 24 + 36 + 27 + 30 + 45 + 32 + 15`)
- **T2 Effective Configuration:** **`43 PASS`**, `0 FAIL` (`12 + 15 + 16`)
- **T3–T6 Live Runtime Qualification:** `0 PASS`, `0 FAIL`, **`74 BLOCKED`** (`10 EI` + `18 ES` + `25 KI/KN` + `21 IT/NET`) plus remote VM connectivity (`T6` / `AC03-43`). Direct integration scripts exit `3` (`QUALIFICATION_PENDING`) when mandatory tests are blocked; Makefile wrappers exit `2` on any nonzero script status.

---

## 3. Mandatory Unmet GATE-01 Exit Criteria

`GATE-01` cannot transition from `GATE_01_QUALIFICATION_PENDING` to `GATE_01_PASSED` until every live qualification obligation below executes and passes against real Docker containers and real Kafka protocol traffic:

1. **Legacy ZooKeeper Runtime (`KIQ-PR01` — `IT01`–`IT17`, `NET01`–`NET04`):** 3-ZooKeeper + 3-broker `7.5.0` startup, strict health, readiness probe, topic/data persistence across stop/start and down/up, durability baseline, resource limits, external connectivity, and guarded cleanup.
2. **Modern KRaft Runtime (`KIQ-PR02` — `KI01`–`KI20`, `KN01`–`KN05`):** 3-controller + 3-broker `8.2.5` image/entrypoint verification, static 3-voter quorum, broker registration, persistent Cluster ID across restarts, produce/consume, transactional isolation (`KraftTxProbe`), exact consumer-offset persistence, controller/broker recovery, and guarded cleanup.
3. **Simultaneous Dual-Environment Isolation (`KIQ-PR03` — `EI01`–`EI10`):** Concurrent operation of independent secure `integration` and `resilience-lab` clusters on one Docker daemon, distinct Cluster IDs/networks/volumes/CAs, cross-environment trust/credential rejection, and isolated purge without sibling impact.
4. **Live Transport, Authentication, ACL & Admission Security (`KIQ-PR03` — `ES01`–`ES18`):** `CONTROLLER:SSL` mTLS, `INTERNAL`/`EXTERNAL` `SASL_SSL` (`SCRAM-SHA-512`), TLS hostname/CA rejection, SCRAM revocation, `StandardAuthorizer` deny-by-default & cross-namespace ACL enforcement (`app-a` vs `app-b`), redacted diagnostics, secure management tools, and live lab admission verification.
5. **Independent Remote Client VM Connectivity (`T6` / `NET03` / `KN03`):** Real external client connectivity from a separate VM verifying advertised listener routing under both legacy/plaintext and secure `SASL_SSL` modes.
6. **Static ShellCheck (`T0.7`):** Execute `make test-static` with `shellcheck` installed on the qualification host.

---

## 4. Required Qualification Host Specification to Clear GATE-01

To execute all four live qualification suites (including simultaneous dual 6-node KRaft clusters for `EI01`–`EI10` under `local-dev` sizing: `2 x 9.2 GiB = 18.4 GiB` container limits):

- **Primary Qualification Host:** Dedicated Linux VM (Ubuntu 22.04/24.04 or Debian 12, `linux/amd64` or `linux/arm64`) with:
  - **RAM:** `>= 24 GiB` (recommended `32 GiB` for comfortable dual-cluster `EI01`–`EI10` headroom)
  - **vCPUs:** `>= 8` vCPUs
  - **Free Docker Volume Storage:** `>= 40 GiB` on `/var/lib/docker`
  - **Tools:** Docker Engine 24+, Docker Compose v2+, Python 3.10+, OpenSSL 3+, `keytool`, `shellcheck`
  - **Pre-pulled Images:** `confluentinc/cp-kafka:8.2.5`, `confluentinc/cp-kafka:7.5.0`, `confluentinc/cp-zookeeper:7.5.0`, `kafbat/kafka-ui:v1.5.1`, `provectuslabs/kafka-ui:v0.7.2`, `bitnamilegacy/jmx-exporter:1.4.0`
- **Secondary Client VM (for `NET03`, `KN03`, `T6`):** Separate lightweight Linux VM (`2 vCPU`, `4 GiB RAM`) with network reachability to the primary host's advertised external broker ports and Kafka CLI / OpenSSL tools.

### Execution Runbook on Authorized Qualification Host

```bash
git checkout feature/environment-isolation-security
make test-static
make test-config
make test-unit
KAFKA_RUNTIME=kraft make pull && make pull
make test-integration-legacy
make test-integration-kraft
make test-integration-isolation
make test-integration-security
```

All four live runners exit `0` only when every mandatory case in the suite passes with zero `FAIL`, `BLOCKED`, `NOT_RUN`, or `SKIPPED` outcomes.
