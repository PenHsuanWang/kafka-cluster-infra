# KIQ-PR03 Architecture — Environment Isolation & Security

## 1. Overview

KIQ-PR03 completes **Phase I — Infrastructure Foundation** by extending the KIQ dual-runtime platform with:

1. **First-class independent environments** (`ENVIRONMENT=local-dev|integration|resilience-lab|performance`) with persistent non-secret identity manifests, independent project/network/port/volume/CA/credential ownership, and fail-closed cross-environment collision guards.
2. **Modern KRaft transport and access security** (`KAFKA_SECURITY_MODE=sasl_ssl`) composed via `docker-compose.kraft.security.yml` on top of the dedicated three-controller, three-broker Confluent Platform `8.2.5` (Apache Kafka `4.2`) runtime.
3. **Environment-scoped TLS PKI and protected secret lifecycle** (`scripts/lib/security.sh`, `scripts/security-bootstrap.sh`) supporting both locally generated per-environment CAs and explicit externally supplied certificates without silent CA regeneration.
4. **Declarative SCRAM-SHA-512 principal policy and deny-by-default `StandardAuthorizer` ACL isolation** (`config/security/principals.example.yml`, `scripts/acl-bootstrap.sh`).
5. **Fail-closed fault-environment admission boundary** (`scripts/environment-admission.sh`) preparing a safe foundation for Phase III fault injection (`KIQ-PR07`–`KIQ-PR09`).

The existing legacy ZooKeeper `7.5.0` runtime (`docker-compose.yml`), its nine persistent volumes, and default `KAFKA_RUNTIME=zookeeper` / `PLAINTEXT` trusted-development behavior remain completely preserved. Legacy mode explicitly rejects unsupported `KAFKA_SECURITY_MODE=sasl_ssl` rather than silently downgrading.

---

## 2. Independent Configuration Axes (WP03.1)

KIQ-PR03 separates four orthogonal configuration axes so environment purpose, architecture, sizing, and security never conflate:

| Axis | Variable | Allowed Values | Notes |
|---|---|---|---|
| **Environment Purpose** | `ENVIRONMENT` | *(empty/legacy)*, `local-dev`, `integration`, `resilience-lab`, `performance` | Loads reference preset `config/environments/<ENVIRONMENT>.env` when set. Omitted `ENVIRONMENT` preserves exact PR01/PR02 defaults. |
| **Runtime Architecture** | `KAFKA_RUNTIME` | `zookeeper`, `kraft` | Omitted defaults to `zookeeper`; named secure environments default to `kraft` unless explicitly overridden (explicit `zookeeper` + `sasl_ssl` fails closed). |
| **Resource Sizing** | `PROFILE` | `local-dev`, `integration`, `performance`, `legacy-8g` | Independent CPU, memory, and JVM heap budgets from `config/profiles/<PROFILE>.env`. |
| **Security Posture** | `KAFKA_SECURITY_MODE` | `plaintext`, `sasl_ssl` | `local-dev` defaults to `plaintext`; `integration`, `resilience-lab`, and `performance` default to `sasl_ssl`. |
| **Fault Admission Policy** | `ENVIRONMENT_FAULT_POLICY` | `deny`, `allow_authorized` | `allow_authorized` is permitted **only** when `ENVIRONMENT=resilience-lab`. |

### Deterministic Configuration Precedence

Resolved identically across all scripts via `scripts/lib/runtime.sh` without shell-executing `.env` files:

1. Explicit shell environment variables (highest)
2. Explicit `ENV_FILE=<path>`
3. Named environment preset (`config/environments/<ENVIRONMENT>.env`)
4. Named resource profile (`config/profiles/<PROFILE>.env`)
5. Repository root `.env` (non-secret local defaults)
6. Hardcoded safe fallbacks in `runtime.sh` / Compose definitions (lowest)

---

## 3. Environment Isolation & Reference Allocation Matrix (WP03.2)

Each independent environment owns its own Compose project name, Docker daemon binding, Docker bridge network/subnet, published host port range, Kafka Cluster ID, 6 KRaft persistent volumes (or 9 legacy volumes), non-secret environment manifest, CA/TLS certificates, SCRAM credentials, and ACL policy.

| Reference Environment | Default Runtime | Default Security | Fault Policy | Project Name | Subnet | External Broker Ports | Auxiliary Ports (UI / JMX Exp / JMX) |
|---|---|---|---|---|---|---|---|
| *(legacy default / omitted)* | `zookeeper` | `plaintext` | `deny` | `kafka-prod-cluster` | `172.25.0.0/16` | `9092–9094` | `8080` / `5556` / `9999–10001` |
| `local-dev` | `zookeeper` (or `kraft`) | `plaintext` | `deny` | `kiq-local-dev` | `172.26.0.0/16` | `9092–9094` | `8080` / `5556` / `9999–10001` |
| `integration` | `kraft` | `sasl_ssl` | `deny` | `kiq-integration` | `172.27.0.0/16` | `19092–19094` | Excluded by default (`18080` / `15556` opt-in; no JMX host ports) |
| `resilience-lab` | `kraft` | `sasl_ssl` | `allow_authorized` | `kiq-resilience-lab` | `172.28.0.0/16` | `29092–29094` | Excluded by default (`28080` / `25556` opt-in; no JMX host ports) |
| `performance` | `kraft` | `sasl_ssl` | `deny` | `kiq-performance` | `172.29.0.0/16` | `39092–39094` | Excluded by default (`38080` / `35556` opt-in; no JMX host ports) |

> **Isolation Qualification Note:** Separate Docker networks, ports, volumes, CAs, and credentials provide logical and operational isolation between concurrent environments on a shared Docker daemon. They do **not** provide hardware or kernel-level physical resource isolation (noisy-neighbor CPU/I/O contention remains possible on a shared host). Dedicated VMs remain required for physical failure and host-level fault-injection experiments.

### Persistent Environment Manifest (`scripts/lib/environment.sh`)

Stored outside Git at `${KIQ_STATE_DIR:-~/.kiq}/environments/<docker_daemon_id>/<compose_project>.json` (`0600`, zero secrets):

```json
{
  "schema_version": 1,
  "environment_id": "env-<16-hex>",
  "environment_name": "integration",
  "runtime_mode": "kraft",
  "compose_project": "kiq-integration",
  "docker_daemon_id": "<verified-daemon-id>",
  "repo_root": "<canonical-checkout-path>",
  "cluster_id": "<verified-kafka-cluster-id>",
  "security_mode": "sasl_ssl",
  "fault_policy": "deny",
  "subnet": "172.27.0.0/16",
  "external_ports": [19092, 19093, 19094],
  "expected_volumes": [
    "kiq-integration_kraft-controller-1-metadata",
    "kiq-integration_kraft-controller-2-metadata",
    "kiq-integration_kraft-controller-3-metadata",
    "kiq-integration_kraft-broker-1-data",
    "kiq-integration_kraft-broker-2-data",
    "kiq-integration_kraft-broker-3-data"
  ],
  "expected_network": "kiq-integration_kafka-network",
  "state": "initialized"
}
```

**Fail-Closed Manifest Rules (R03, R13):**
- **Immutable Identity Fields:** `environment_id`, `environment_name`, `runtime_mode`, `compose_project`, `docker_daemon_id`, `repo_root`, `security_mode`, `fault_policy`, `network_name`, `volume_keys`, `subnet`, and `cluster_id` (once established). Initialized KRaft manifests MUST carry a valid 22-character base64url `cluster_id` matching the persisted KRaft identity record.
- **Controlled Mutable Fields:** `state` (`initializing -> initialized` only), `updated_at_utc`, and `published_ports` (compared completely against active effective external + auxiliary ports; authorized changes must use `kiq_env_update_ports_manifest` after verifying ownership and cross-environment collision checks — unauthorized port drift fails closed).
- **Anti-Relabeling & Anti-Downgrade:** Changing `ENVIRONMENT`, `ENVIRONMENT_FAULT_POLICY`, `KAFKA_SECURITY_MODE`, or `KAFKA_RUNTIME` against an existing manifest is rejected before any mutation.
- **Cross-Environment Collision Detection:** Preparing an environment checks ALL sibling manifests under the same daemon for overlapping project names, CIDR subnets, or published host ports, failing closed on any malformed/unreadable sibling manifest.
- **Legacy Compatibility:** Existing legacy deployments without a PR03 environment manifest continue working through PR01/PR02 ownership checks without silent manifest adoption.

---

## 4. Secure KRaft Listener, TLS & Authorizer Architecture (WP03.4–WP03.6)

When `KAFKA_RUNTIME=kraft` and `KAFKA_SECURITY_MODE=sasl_ssl`, `scripts/lib/runtime.sh` and `scripts/compose.sh` automatically overlay `docker-compose.kraft.security.yml` on `docker-compose.kraft.yml`.

```mermaid
flowchart LR
  subgraph ControlPlane["Dedicated KRaft Controllers (101..103) — CONTROLLER:SSL (mTLS)"]
    C1["kafka-controller-1:9093<br/>StandardAuthorizer + mTLS"]
    C2["kafka-controller-2:9093<br/>StandardAuthorizer + mTLS"]
    C3["kafka-controller-3:9093<br/>StandardAuthorizer + mTLS"]
    C1 <--> C2
    C2 <--> C3
    C1 <--> C3
  end

  subgraph DataPlane["Dedicated Kafka Brokers (1..3) — SASL_SSL (SCRAM-SHA-512)"]
    B1["kafka-1 (node 1)<br/>INT :19092 SASL_SSL<br/>EXT :19092..39092 SASL_SSL"]
    B2["kafka-2 (node 2)<br/>INT :19093 SASL_SSL<br/>EXT :19093..39093 SASL_SSL"]
    B3["kafka-3 (node 3)<br/>INT :19094 SASL_SSL<br/>EXT :19094..39094 SASL_SSL"]
  end

  subgraph Clients["Authenticated Clients (No PLAINTEXT, No Unauth JMX)"]
    Admin["kiq-admin / kiq-operator"]
    AppA["app-a-producer / app-a-consumer<br/>prefix: app-a.*"]
    AppB["app-b-producer / app-b-consumer<br/>prefix: app-b.*"]
  end

  B1 & B2 & B3 -- "mTLS (CN=kiq-broker)" --> ControlPlane
  Admin & AppA & AppB -- "TLS + SCRAM-SHA-512" --> DataPlane
```

### Listener Matrix (`sasl_ssl` Mode)

| Listener | Nodes | Protocol | Mechanism | Client Auth / Hostname Verification | Host Publication |
|---|---|---|---|---|---|
| `CONTROLLER` (`9093`) | Controllers `101..103` & Broker->Controller client | `SSL` | Mutual TLS (`CN=kafka-controller-1..3`, `CN=kafka-1..3`, `CN=kiq-admin`) mapped via `KAFKA_SSL_PRINCIPAL_MAPPING_RULES` | `ssl.client.auth=required`; `ssl.endpoint.identification.algorithm=HTTPS`; `TLSv1.3,TLSv1.2` | **Never published** |
| `INTERNAL` (`19092..19094`) | Brokers `1..3` (inter-broker + Docker internal clients) | `SASL_SSL` | `SCRAM-SHA-512` (JAAS file `/etc/kafka/secrets/broker_jaas.conf`) | Server TLS (`HTTPS` hostname verification) + SCRAM-SHA-512 | **Never published** |
| `EXTERNAL` (`9092..9094` / env ports) | Brokers `1..3` (host & remote clients) | `SASL_SSL` | `SCRAM-SHA-512` | Server TLS (`HTTPS` hostname verification) + SCRAM-SHA-512 | Configurable bind (`127.0.0.1` default) |
| Unauthenticated JMX (`9999..10001`) | Brokers `1..3` | **Disabled** | `KAFKA_JMX_OPTS=""` & `ports: !override` | Removed from host port bindings in secure mode | **Not published** |
| Auxiliary (`kafka-ui`, `jmx-exporter`) | Optional | **Excluded by default** | Gated behind Compose profile `secure-auxiliary-optin` | Never required for secure Kafka startup | Opt-in only |

### Canonical TLS Principal Mapping & Communication Paths (R02)

All six KRaft nodes set:
- `KAFKA_SSL_PRINCIPAL_MAPPING_RULES=RULE:^CN=([a-zA-Z0-9._-]+)(,.*)?$/$1/,RULE:^.*,CN=([a-zA-Z0-9._-]+)(,.*)?$/$1/,DEFAULT`
- `KAFKA_SUPER_USERS=User:kafka-controller-1;User:kafka-controller-2;User:kafka-controller-3;User:kafka-1;User:kafka-2;User:kafka-3;User:kiq-broker;User:kiq-admin`

Communication path authentication:
- **Controller-to-controller (`CONTROLLER:SSL`):** Mutual TLS; each controller presents `/O=KIQ/OU=<project>/CN=kafka-controller-<n>` -> `User:kafka-controller-<n>` (in `super.users`).
- **Broker-to-controller (`CONTROLLER:SSL`):** Mutual TLS; each broker presents `/O=KIQ/OU=<project>/CN=kafka-<n>` -> `User:kafka-<n>` (in `super.users`).
- **Controller-to-broker:** In KRaft (Apache Kafka 4.2), brokers pull metadata fetches/snapshots over `CONTROLLER:SSL`; controllers do not open separate push sockets to brokers.
- **Inter-broker (`INTERNAL:SASL_SSL`):** `SCRAM-SHA-512` via `/etc/kafka/secrets/broker_jaas.conf` (`username="kiq-broker"`) -> `User:kiq-broker` (in `super.users`).
- **Reserved names:** `scripts/lib/security.sh` enforces `system_principals.admin=kiq-admin` and `system_principals.broker=kiq-broker` and rejects any policy override or application principal colliding with reserved infrastructure identities.

### Authorization & Principal Separation (`config/security/principals.example.yml`)

All six nodes enable `org.apache.kafka.metadata.authorizer.StandardAuthorizer` with `KAFKA_ALLOW_EVERYONE_IF_NO_ACL_FOUND=false` (deny-by-default).

| Category | Principal | Auth Mechanism | `super.users`? | Effective Scope |
|---|---|---|---|---|
| Infrastructure Broker | `User:kiq-broker` | SCRAM-SHA-512 + Broker mTLS (`CN=kiq-broker`) | Yes | Inter-broker replication & controller registration |
| Infrastructure Controller | `User:kafka-controller-1..3`, `User:kiq-controller-admin` | Controller mTLS | Yes | Quorum Raft replication & `kafka-metadata-quorum` administration |
| Infrastructure Admin | `User:kiq-admin` | SCRAM-SHA-512 (pre-formatted via `--add-scram`) | Yes | SCRAM user provisioning, ACL bootstrap, administrative management |
| Operator | `User:kiq-operator` | SCRAM-SHA-512 | **No** | Explicitly granted cluster describe/topic admin ACLs |
| Readiness Probe | `User:kiq-readiness` | SCRAM-SHA-512 | **No** | Scoped strictly to `kiq-readiness-probe-` topic/group prefixes |
| Monitor | `User:kiq-monitor` | SCRAM-SHA-512 | **No** | Read-only cluster, topic, and group `DESCRIBE` |
| App A Producer | `User:app-a-producer` | SCRAM-SHA-512 | **No** | `WRITE` + `DESCRIBE` on `app-a.` topics; `WRITE` + `DESCRIBE` on `app-a.tx.` transactional IDs |
| App A Consumer | `User:app-a-consumer` | SCRAM-SHA-512 | **No** | `READ` + `DESCRIBE` on `app-a.` topics & `app-a.` consumer groups |
| App B Producer / Consumer | `User:app-b-producer`, `User:app-b-consumer` | SCRAM-SHA-512 | **No** | Strictly isolated to `app-b.` topic/group/tx prefixes |

Policy validation (`scripts/lib/security.sh`) rejects overlapping application namespace prefixes and any attempt to elevate an application principal to `super_user`.

---

## 5. Certificate Lifecycle, Secret Delivery & Recovery (WP03.3 & WP03.7)

### Storage Layout & Permissions

All generated or imported secrets live outside Git under `${KIQ_STATE_DIR:-~/.kiq}/secrets/<docker_daemon_id>/<compose_project>/` with strict `0700` directory permissions and `0600` private key/keystore/credential permissions:

- `ca/ca.crt`, `ca/ca.key` — Environment-unique self-signed CA (never silently regenerated if already present).
- `nodes/<node>/node.crt`, `node.key`, `keystore.p12`, `truststore.p12`, `keystore_creds`, `key_creds`, `truststore_creds`, `kafka_server_jaas.conf` — Mounted read-only (`/etc/kafka/secrets:ro`) into each container.
- `clients/{admin,controller-admin,operator,readiness,monitor,app-a-producer,app-a-consumer,app-b-producer,app-b-consumer}.properties` — Ready-to-use `--command-config` / client property files referencing container or host truststore paths.
- `bootstrap/bootstrap-scram.args` — Pre-salted PBKDF2-HMAC-SHA512 verifiers consumed once by `config/kraft/guarded-entrypoint.sh` during initial empty-volume `kafka-storage format --add-scram` so `kiq-admin` and `kiq-broker` exist immediately upon quorum boot.
- `metadata.json` — Non-secret certificate SHA-256 fingerprints, validity windows, and SAN inventory.

### Pre-Start Validation, Immutability & Offline Maintenance Contract (R04, R07)

Every secure startup and `scripts/security-bootstrap.sh --validate` verifies:
- Canonical path confinement (no symlinks, no `..` traversal) and restrictive `0700`/`0600` permissions.
- Mandatory `tls-metadata.json` environment binding (`docker_daemon_id`, `compose_project`) — never skipped if absent.
- CA certificate `CA:TRUE`, validity window, and CA certificate/private-key correspondence.
- Exact parsed X.509 SAN token sets (eliminating substring matches such as `kafka-1` matching `kafka-10`), canonical RFC2253 DN-to-principal mapping, and trust-chain validation.
- Actual PKCS12 keystore and truststore passwords (`keystore_creds`, `key_creds`, `truststore_creds`), leaf SHA-256 fingerprints, AND **complete trust-anchor enumeration** across all 7 node truststores, the shared client truststore, and **every issued per-principal truststore under `clients/by-principal/<principal>/truststore.p12`** (`kiq_sec_validate_truststore_anchors` + `kiq_sec_validate_environment_security`, rejecting any unexpected additional trusted CA unless explicitly allowlisted via `KIQ_EXTRA_TRUSTED_CA_FINGERPRINTS`).
- **Host-to-Container UID/GID & 6-Node Mounted Secret Readability (`R15`, `F03`):** `confluentinc/cp-kafka:8.2.5` executes as non-root `appuser` (UID `1000`, GID `1000`). Files must never be world-readable (`o-rwx`). On Linux hosts where host UID differs from `1000`, use `0640` with container GID ownership or matching UID `1000`. `kiq_sec_verify_container_secret_access` validates mounted secret readability across **all six nodes** (`kafka-controller-1..3`, `kafka-1..3`) without printing secret contents, returning `BLOCKED` (`UNKNOWN`) truthfully when the Kafka image is uncached. In qualification mode (`scripts/preflight.sh`), unit-test hooks (`KIQ_SEC_CONTAINER_ACCESS_CMD`) are explicitly rejected (`UNKNOWN` / `mock_test_hook_rejected`) and can never produce genuine live `PASS` evidence.
- Per-principal isolated client secret directories (`clients/by-principal/<principal>/`) so application containers mount ONLY their own principal's properties and truststore.
- **CA Immutability & Staged Offline Replacement (`R04`, `R15`, `F01`):** Missing `ca.crt`, `ca.key`, or `secrets_dir` on an already-initialized or partially initialized environment fails closed and **never** silently regenerates a new CA or reformats Kafka storage. All mutating `security-bootstrap.sh` operations (`--init`, `--replace-certs`, `--import-dir`) acquire the shared daemon+project lifecycle lock; `--replace-certs` and `--import-dir` require offline maintenance (stopped containers), stage + validate complete replacement material before atomic swap, and preserve `credentials/principals.secret.json`, `credentials/principal-state.json`, and `tls-metadata.json` ownership metadata.

### Durable Principal State Machine, Non-Atomicity & Recovery (`R06`, `R12`, `R14`, `F01`, `F02`)

- All mutating `scripts/acl-bootstrap.sh` operations (`--apply`, `--revoke-user`, `--reenroll-user`) acquire the shared daemon+project lifecycle lock (supporting verified nested re-entry from `start-cluster.sh` without deadlock) and validate environment manifest & strict schema-v2 `principal-state.json` ownership/permissions/consistency BEFORE any Kafka call.
- **Established Principal State Preservation (`F01`):** Missing `principal-state.json` is permitted ONLY during authorized first initialization or interrupted first-bootstrap recovery (`environment.json` `state=initializing`, or a genuinely clean standalone cluster with zero managed SCRAM/ACLs). For an established environment (`state=initialized`, or existing managed SCRAM/ACLs detected in Kafka), missing `principal-state.json` fails closed BEFORE any Kafka mutation so previously revoked credentials are never silently recreated. **State Recovery Procedure:** restore `principal-state.json` (mode `0600`) from protected backup, or audit live Kafka users (`kafka-configs --describe --entity-type users`) and ACLs (`kafka-acls --list`), reconstruct a verified schema-v2 `principal-state.json` reflecting actual `ACTIVE` and `REVOKED` principals, and verify via `acl-bootstrap.sh --verify`.
- `scripts/acl-bootstrap.sh` provisions dynamic SCRAM-SHA-512 users via Kafka 4.2 `kafka-configs --add-config-file /dev/stdin` (`SCRAM-SHA-512=[iterations=8192,password=...]`), keeping credentials off process `argv` and redacting error streams.
- **Crash-Safe 4-State Lifecycle & Compensating Cleanup (`ACTIVE`, `REVOCATION_PENDING`, `REVOKED`, `REENROLLMENT_PENDING`):** Local JSON persistence and Kafka metadata mutations are **not atomic**; `principal-state.json` records local `status` separately from observed/compensated `kafka_access_state` (`VERIFIED_ACTIVE`, `VERIFIED_REVOKED`, `COMPENSATED_REVOKED`, `RESIDUAL_ACCESS_POSSIBLE`):
  - `--revoke-user <principal>` rejects reserved infrastructure principals (`exit 2`), persists `REVOCATION_PENDING` BEFORE touching Kafka, deletes SCRAM & ACLs fail-closed, re-queries Kafka to confirm absence, and finalizes `REVOKED` (`VERIFIED_REVOKED`) only after verification. Interrupted revocations are reconciled idempotently by the next `--apply` without recreating credentials.
  - `--reenroll-user <principal> --confirm-reenroll <principal>` persists `REENROLLMENT_PENDING`, reconciles any residual SCRAM/ACLs from prior interrupted attempts, rotates credentials & applies policy ACLs, verifies live Kafka SCRAM + ACLs, and finalizes `ACTIVE` (`VERIFIED_ACTIVE`). If failure occurs after SCRAM creation, partial ACL creation, verification, or right before `ACTIVE` persistence, `compensate_failed_reenrollment()` performs best-effort removal of residual SCRAM/ACLs and re-queries Kafka to record `COMPENSATED_REVOKED` or `RESIDUAL_ACCESS_POSSIBLE` while keeping local `status=REENROLLMENT_PENDING`. Ordinary `--apply` refuses silent activation; operators reconcile explicitly via `--revoke-user` or `--reenroll-user --confirm-reenroll`.
- **Managed History & Mandatory Post-Apply Verification (`R14`):** `principal-state.json` tracks `managed_principals_history` and `managed_acls` so removed applications, renamed principals, and narrowed namespaces are reconciled cleanly while unrelated administrator-owned ACLs remain untouched. `kafka-acls --list` parsing fails closed on any unrecognized/malformed line, and `--apply` re-queries live Kafka SCRAM & ACL state before persisting updated state or returning `0`.

### Interrupted Security Bootstrap Recovery (Without Reformatting Cluster Data)

If `scripts/security-bootstrap.sh --init` is interrupted mid-generation before `metadata.json` is written:
- No Kafka data volumes have been formatted yet. Re-running `scripts/security-bootstrap.sh --init` preserves any established `ca.crt`/`ca.key` (never rotating an already-trusted CA silently) and completes missing node artifacts safely.
- If a node certificate becomes corrupted or approaches expiration on an already-initialized cluster, run `scripts/security-bootstrap.sh --replace-certs` followed by `make restart` — **never** purge or reformat the cluster's KRaft metadata/data volumes.

### Secret Threat Boundary

Repository scripts enforce restrictive local filesystem permissions, read-only container secret mounts, no inline secrets in Compose YAML or `git`, and diagnostic output redaction (`kiq_sec_redact_stream`). **Threat boundary statement:** Host `root` users and users with direct Docker daemon administrator privileges are outside this boundary and can inspect container memory, host filesystem state, or daemon volumes directly. Production deployments should supply externally managed PKI and secret stores.

---

## 6. Fail-Closed Lab Admission Boundary (WP03.9)

`scripts/environment-admission.sh` establishes the fail-closed admission gate for future Phase III fault-injection scenarios (`KIQ-PR07`–`KIQ-PR09`). Every request defaults to `DENY` (`exit 1`) unless **all** checks succeed:

1. `ENVIRONMENT` resolves to `resilience-lab`.
2. `ENVIRONMENT_FAULT_POLICY` resolves to `allow_authorized`.
3. Persistent environment manifest exists, parses cleanly, and confirms `environment_name=resilience-lab`, `fault_policy=allow_authorized`, `runtime_mode`, `compose_project`, `repo_root`, and `state=initialized`.
4. Live Docker daemon ID matches manifest `docker_daemon_id`.
5. **Independent live Kafka Cluster ID verification (`R01`):** Performs a bounded authenticated `kafka-metadata-quorum describe --status` query directly against the target project's controller quorum and verifies the returned 22-character Cluster ID matches both the persisted manifest and any optional `--expected-cluster-id` assertion (caller arguments can never bypass the live query).
6. Requested `--operation` is in the explicit allowlist (`broker_stop`, `controller_stop`, `broker_restart`, `controller_restart`, `network_fault`, `disk_pressure`, `qualification_probe`).
7. Operator passed explicit `--authorize-lab "<compose_project>:<live_cluster_id>"` matching both the active project and live/manifest Cluster ID.

Project-name prefixes alone (or arbitrary `LAB=true` environment variables) never grant admission. **Point-in-time revalidation policy:** An `ALLOW` output (`ephemeral_decision: true`, `revalidation_required: true`) is **not** a reusable authorization token for indefinite future use; future Phase III scenarios must re-run `environment-admission.sh` immediately before executing each fault.

---

## 7. Supported Operator Contract & Deferred Scope

- **Single Authoritative Operator:** Retains PR02's single-authoritative-operator contract and local daemon+project exclusive lifecycle lock (`scripts/lib/kraft-storage.sh`). Multi-operator distributed coordination across independent workstations remains explicitly unsupported in PR03.
- **Deferred to Subsequent Phases:** Prometheus/Grafana/Alertmanager observability (`KIQ-PR04`), administrator toolkit (`KIQ-PR05`), continuous workload & data-integrity engine (`KIQ-PR06`), fault-injection scenarios (`KIQ-PR07`–`KIQ-PR09`), performance qualification (`KIQ-PR10`), and DR runbooks (`KIQ-PR11`–`KIQ-PR12`).
