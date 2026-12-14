# KIQ-PR02 Architecture — Modern Dedicated KRaft Runtime

## 1. Overview

KIQ-PR02 introduces a modern Apache Kafka 4.2 dedicated KRaft runtime (`docker-compose.kraft.yml`) alongside the preserved legacy ZooKeeper-based runtime (`docker-compose.yml`). Both runtimes share the hardened PR01 configuration contract, preflight gate, lifecycle safety guards, strict health exit contract, and bounded readiness probe through an explicit mode selector (`KAFKA_RUNTIME=zookeeper|kraft`).

```mermaid
flowchart LR
  subgraph ControlPlane["Dedicated KRaft Control Plane (Static 3-Voter Quorum)"]
    C1["kafka-controller-1<br/>node.id=101<br/>:9093 (internal)"]
    C2["kafka-controller-2<br/>node.id=102<br/>:9093 (internal)"]
    C3["kafka-controller-3<br/>node.id=103<br/>:9093 (internal)"]
    C1 <--> C2
    C2 <--> C3
    C1 <--> C3
  end

  subgraph DataPlane["Dedicated Kafka Brokers (RF=3, Min ISR=2)"]
    B1["kafka-1 (node.id=1)<br/>INT :19092 | EXT :9092"]
    B2["kafka-2 (node.id=2)<br/>INT :19093 | EXT :9093"]
    B3["kafka-3 (node.id=3)<br/>INT :19094 | EXT :9094"]
  end

  subgraph Aux["Optional Observability"]
    UI["Kafbat Kafka UI<br/>:8080 (loopback)"]
    JMX["JMX Exporter<br/>:5556 (loopback)"]
  end

  B1 & B2 & B3 --> ControlPlane
  UI --> B1 & B2 & B3
  JMX --> B1
```

---

## 2. Pinned Distribution & Compatibility Matrix (WP02.1)

| Component | Legacy (`KAFKA_RUNTIME=zookeeper`) | Modern (`KAFKA_RUNTIME=kraft`) | Multi-Arch | Support / Notes |
|---|---|---|---|---|
| Kafka Broker / Controller | `confluentinc/cp-kafka:7.5.0` | `confluentinc/cp-kafka:8.2.5` (Apache Kafka 4.2, Java 17+, UBI 9) | `linux/amd64`, `linux/arm64` | CP 8.2 GA `2026-03-04`, Community EOS `2027-03-04`. Multi-arch digest: `sha256:6b896a7b795f72f117247be497bead09c5b13878ca87949ec6dfa2eff23fbf68` (`amd64`: `sha256:67e4ec21...`, `arm64`: `sha256:87ca110e...`). |
| ZooKeeper | `confluentinc/cp-zookeeper:7.5.0` | None (removed in Kafka 4.x) | `linux/amd64`, `linux/arm64` | Legacy mode only |
| Optional Kafka UI | `provectuslabs/kafka-ui:v0.7.2` | `kafbat/kafka-ui:v1.5.1` (`sha256:c0585fdf...`) | `linux/amd64`, `linux/arm64` | `provectuslabs/kafka-ui` was archived in 2024 and is incompatible with Kafka 4.x APIs; `kafbat/kafka-ui:v1.5.1` provides active Kafka 4.x KRaft support without ZooKeeper. |
| Optional JMX Exporter | `bitnamilegacy/jmx-exporter:1.4.0` | `bitnamilegacy/jmx-exporter:1.4.0` | `linux/amd64`, `linux/arm64` | Loopback-only (`127.0.0.1:5556`) |

### Future Upgrade Policy

Confluent Platform 8.2 Community Software reaches End of Support on **March 4, 2027**. Prior to EOS, the repository must qualify and pin a newer maintained Confluent Platform 8.x Community image (e.g., `8.3.x` / `8.4.x` or successor) via the same T0–T4 qualification harness without unpinned `:latest` tags.

---

## 3. Dedicated Controller & Broker Topology (WP02.2)

- **Static 3-Voter Quorum:** `101@kafka-controller-1:9093,102@kafka-controller-2:9093,103@kafka-controller-3:9093` (fixed membership; dynamic controller membership administration is deferred out of PR02).
- **Strict Role Separation:**
  - Controllers (`kafka-controller-1..3`, IDs `101..103`): `KAFKA_PROCESS_ROLES=controller`, `KAFKA_LISTENERS=CONTROLLER://0.0.0.0:9093`, **no published host ports**, no application client listener.
  - Brokers (`kafka-1..3`, IDs `1..3`): `KAFKA_PROCESS_ROLES=broker`, `INTERNAL://0.0.0.0:19092..19094` (never published), `EXTERNAL://0.0.0.0:9092..9094` (bound to `127.0.0.1` by default).
- **Durability Baseline Preserved:** `default.replication.factor=3`, `min.insync.replicas=2`, `offsets.topic.replication.factor=3`, `transaction.state.log.replication.factor=3`, `transaction.state.log.min.isr=2`, `auto.create.topics.enable=false`, `unclean.leader.election.enable=false`.

---

## 4. Persistent Cluster Identity & Storage Safety (WP02.4)

### Independent Persistent Volumes

| Mode | Volume Count | Volume Keys | Container Mount |
|---|---:|---|---|
| `zookeeper` (legacy) | 9 | `zookeeper-1..3-data`, `zookeeper-1..3-logs`, `kafka-1..3-data` | `/var/lib/zookeeper/*`, `/var/lib/kafka/data` |
| `kraft` (modern) | 6 | `kraft-controller-1..3-metadata`, `kraft-broker-1..3-data` | `/var/lib/kafka/data` (each volume carries `com.kiq.runtime=kraft`) |

Broker metadata caches and topic log segments share each broker's dedicated `kraft-broker-<n>-data` volume at `KAFKA_LOG_DIRS=/var/lib/kafka/data`, while controller Raft metadata logs reside exclusively on independent `kraft-controller-<n>-metadata` volumes (`KAFKA_METADATA_LOG_DIR=/var/lib/kafka/data`).

### Seven-Case Pre-Start Safety Guard (`scripts/lib/kraft-storage.sh`) & Guarded Entrypoint (`config/kraft/guarded-entrypoint.sh`)

Because `confluentinc/cp-kafka:8.2.5`'s entrypoint automatically invokes `kafka-storage format --ignore-formatted`, KIQ-PR02 enforces **defense-in-depth** at both the operator lifecycle layer (`scripts/lib/kraft-storage.sh`) and the container entrypoint layer (`config/kraft/guarded-entrypoint.sh`, mounted read-only on all 6 KRaft nodes):

- **Operator-Layer Shared Exclusive Lifecycle Lock (`scripts/lib/kraft-storage.sh`, `scripts/start-cluster.sh`, `scripts/stop-cluster.sh`):** All supported KRaft lifecycle mutations (`start`, `restart`, `stop`, `down`, `purge`) share one atomic `O_CREAT|O_EXCL` daemon+project lock (`${KIQ_STATE_DIR:-~/.kiq}/identities/<daemon_id>/<project>.init.lock`) acquired **before** inspecting volumes or identity records so the complete check-and-mutate interval is race-free. Nested lifecycle calls (`restart -> start`) re-enter safely via a verified per-lock `owner_token`, while forged tokens and concurrent operations fail closed without auto-deleting any lock (manual stale-lock recovery guidance is printed on contention). First-time initialization against a remote Docker daemon requires explicit opt-in (`KIQ_CONFIRM_SINGLE_OPERATOR_INIT=true`, documenting the single-authoritative-operator contract for PR02). Volume inspection fails closed on `UNREADABLE`, `UNREADABLE_META`, `LIST_FAILED`, and `CORRUPT_META` (`version != 1`, invalid UUID, or invalid `node.id`) — never silently treating read/list failures as `EMPTY`.
- **Container-Layer Auto-Format Guard (`config/kraft/guarded-entrypoint.sh`):** Rejects container start unless `CLUSTER_ID`, `KAFKA_NODE_ID`, and readable `/var/lib/kafka/data` match expectations. Persisting the container-local one-time guard marker (`/var/tmp/kiq-kraft-formatted.once`) is fail-closed on BOTH fresh initialization and initialized-node startup (marker write errors are never ignored). Initial formatting is permitted **only** on an explicitly empty volume when `KIQ_KRAFT_ALLOW_INITIAL_FORMAT=true` AND the marker does not yet exist. Automatic container restarts (`restart: unless-stopped`), `make restart`, or damaged/missing metadata can never trigger silent auto-formatting.
- **Guarded Lifecycle Boundary & Compose Allowlist (`scripts/compose.sh` & `scripts/stop-cluster.sh`):** `scripts/compose.sh` enforces a strict supported-command allowlist **before** Docker invocation in both modes: read-only/diagnostic (`config`, `ps`, `logs`, `images`, `top`, `port`, `version`, `ls`, `events`), image preparation (`pull`), and privileged administrative access (`exec` — explicitly privileged, not a read-only security boundary). Leading global Compose flags and all mutating or volume-removing commands (`down`, `down -v`, `down --volumes`, `rm`, `up`, `start`, `stop`, `restart`, `run`, `create`, etc.) are rejected before Docker is invoked (the wrapper guards repository workflows without claiming to restrict direct Docker daemon administrators). `make restart` executes through `scripts/stop-cluster.sh restart` (exclusive lifecycle lock -> full pre-restart storage audit -> fail-closed ordered shutdown `aux` [if started] -> `brokers` -> `controllers` aborting immediately on broker/controller stop failure -> guarded start). `purge` validates persisted KRaft identity ownership **before** any destructive mutation, revalidates ownership before volume removal, and reports `PARTIAL PURGE FAILURE` (`exit 1`) if volume, identity, or lock cleanup fails.

1. **Fresh authorized project (6 empty/absent volumes, no identity record):** Under the daemon+project lock, generates one 22-character UUID via `kafka-storage random-uuid`, persists `initialized=false` (propagating write failures), boots controllers & brokers with `KIQ_KRAFT_ALLOW_INITIAL_FORMAT=true`, verifies `meta.properties` (`cluster.id` and `node.id`) across all 6 volumes, then atomically marks `initialized=true` (preserving lock & evidence on finalization write failure).
2. **Valid existing storage matching persisted identity:** Reuses exact `KRAFT_CLUSTER_ID` with `KIQ_KRAFT_ALLOW_INITIAL_FORMAT=false` across `stop`/`start`, guarded `restart`, and `down`/`up` with zero destructive formatting.
3. **Wrong stored `cluster.id` or split Cluster ID:** Rejected fail-closed before container start and inside the container entrypoint.
4. **Wrong stored `node.id`:** Rejected fail-closed before container start and inside the container entrypoint.
5. **Legacy/foreign volume present for project (or failed `docker volume ls`):** Rejected fail-closed in both `standard` and `strict` `kiq_verify_project_identity` modes and inside `kiq_kraft_prepare_identity_and_storage`.
6. **Missing metadata in previously initialized storage (`initialized=true` with <6 formatted volumes):** Rejected fail-closed at both operator start/restart and container entrypoint so auto-format cannot silently fabricate replacement metadata.
7. **Partial/interrupted initialization (`initialized=false`), `NON_EMPTY_UNFORMATTED`, `UNREADABLE`, `LIST_FAILED`, `CORRUPT_META`, or untracked formatted volumes:** Preserves lock/evidence and rejects startup with manual recovery guidance.

### Core-Only vs. Full Preflight Separation (`scripts/preflight.sh`)

`scripts/preflight.sh --core-only` (propagated automatically from `scripts/start-cluster.sh --core-only` and `tests/integration/run_kraft_integration_tests.sh`) evaluates only mandatory core Kafka images, memory budgets (`9216 MiB` vs `9984 MiB` in KRaft `local-dev`), and host ports (`6` vs `8`), recording unavailable optional auxiliary UI/JMX images as `auxiliary_images: WARNING` without weakening mandatory Kafka image, storage, or daemon-identity checks.

---

## 5. Architectural Boundaries & Explicit Limitations

- **Single Physical Failure Domain:** Running all 6 containers on one Docker host provides logical process/storage isolation for development, integration testing, and controlled lab exercises — **not** physical host-level high availability. This deployment is **not** declared production-ready.
- **PLAINTEXT Security Boundary:** All listeners use unencrypted, unauthenticated `PLAINTEXT` (loopback `127.0.0.1` by default). Restrict any non-loopback `KAFKA_EXTERNAL_BIND_ADDRESS` strictly to trusted private networks. Full TLS, SASL, ACLs, and multi-environment isolation belong to **KIQ-PR03**.
- **Static Quorum Membership:** Controller voter membership (`101, 102, 103`) is fixed for PR02. Dynamic controller membership administration is out of scope.
- **No Automatic Legacy Migration:** Legacy ZooKeeper deployments (`kafka-prod-cluster`) and modern KRaft deployments (`kafka-kraft-cluster`) are strictly isolated. Starting a KRaft cluster creates a new independent cluster and never migrates, adopts, or modifies legacy ZooKeeper data volumes.
- **Deferred Work Packages:** Full observability stack (PR04), administrator toolkit (PR05), continuous workload & integrity engine (PR06), fault injection & chaos scenarios (PR07–PR09), performance qualification (PR10), and disaster recovery runbooks (PR11–PR12) remain strictly out of scope.
