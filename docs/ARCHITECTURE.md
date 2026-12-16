# Architecture: DeviceMon Monitoring & Alerting Platform

## 1. Repository layout (polyrepo)

| Repository | Type | Released as | Depends on |
|---|---|---|---|
| `event-contracts` | library | `com.devicemon:event-contracts:1.1.0` | – |
| `common` | Spring Boot starter | `com.devicemon:common:1.0.0` | Spring Boot BOM |
| `user-service` | service | `ghcr.io/<org>/user-service` | event-contracts, common |
| `device-service` | service | `ghcr.io/<org>/device-service` | event-contracts, common |
| `alert-rule-service` | service | `ghcr.io/<org>/alert-rule-service` | event-contracts, common |
| `metric-service` | service | `ghcr.io/<org>/metric-service` | event-contracts, common |
| `alert-service` | service | `ghcr.io/<org>/alert-service` | event-contracts, common |
| `api-gateway` | service | `ghcr.io/<org>/api-gateway` | – |
| `infra` | ops | – | docker-compose, Keycloak realm, topics, scripts, docs |

Rules that keep this a *real* polyrepo rather than a distributed monolith:
- **Services never share source.** They consume `event-contracts` and `common` as **released, versioned artifacts** from GitHub Packages. Upgrading is a one-line version bump per service, on that team's schedule. Locally they come from `~/.m2` after `mvn install`; the registry is only configured in the `github-packages` Maven profile, which CI turns on.
- **`event-contracts` follows semantic versioning.** Minor versions are additive only (e.g. 1.1.0 added `customerOrgId`/`technicianIds` to `DeviceSnapshotEvent`). Consumers ignore unknown JSON fields, so producers and consumers can upgrade in any order. Breaking changes mean a new topic (`*.v2`) and a migration period.
- **`common` is infrastructure only** (security, outbox, Kafka error handling, errors, device-access read model), never business logic. If two services need the same *domain* rule, one service owns it and publishes the result.
- **Each repo has its own CI** (`.github/workflows/ci.yml`): libraries publish on a `v*` tag; services run `mvn verify` (unit + Testcontainers) and push an image on `main`.
- **`infra` owns what is shared at runtime:** topics, the Keycloak realm and local orchestration.

## 2. Assumptions

| Topic | Assumption | Design impact |
|---|---|---|
| Scale | 1M devices × 4 metrics / 60 s ≈ **67k metrics/s** avg, ~200k/s peak | Async log-based ingest, horizontal scaling |
| Storage | ~100 B/row → ~580 GB/day raw | Time-series storage, partitioning, retention |
| Latency | Metric → alert within **seconds** | Asynchronous stream evaluation |
| Durability | Losing a reading is tolerable; **missing a CRITICAL alert is not** | `acks=all`, at-least-once + idempotent consumers |
| Consistency | Rule, ownership and role changes may take effect a few seconds later | Event-driven projections |
| Customers | A customer is a **company** (organization) with several users | `device.customer_org_id`; the org id travels in the token |
| Devices | Devices don't hold user credentials; an **edge gateway / collector** authenticates as a Keycloak service account | `DEVICE_GATEWAY` role |

## 3. Services

| Service | Owns (single writer) | DB | Publishes | Consumes |
|---|---|---|---|---|
| **api-gateway** | routing, edge JWT check | – | – | – |
| **user-service** | customer organizations, user profiles; user lifecycle **in Keycloak** | `user_db` | `organization.events.v1`, `user.events.v1` | – |
| **device-service** | devices, **owning organization**, **technician assignments** | `device_db` | `device.events.v1` | organization.events, user.events |
| **alert-rule-service** | alert rules | `alert_rule_db` | `rule.events.v1` | device.events |
| **metric-service** | ingestion + raw history | `metric_db` (**MongoDB**, time-series collection) | `metrics.raw.v1` | device.events |
| **alert-service** | alert instances | `alert_db` | `alert.events.v1` | metrics.raw, rule.events, device.events |

**Polyglot persistence.** Every service owns its database, so each picks the store that fits: the transactional services use PostgreSQL (alerts need partial unique indexes, row locks and the outbox in one transaction), while metric-service stores append-only readings in a MongoDB **time-series collection** (bucketed and compressed per device and metric, automatic expiry, scales out by sharding on `deviceId`). Nothing outside metric-service changes, because other services only see its events.

```mermaid
flowchart LR
    UI[Operator UI] -- OIDC login --> KC[Keycloak]
    EG[Edge gateway] -- client credentials --> KC
    UI -- Bearer JWT --> GW[API Gateway]
    EG -- Bearer JWT --> GW
    GW --> US[user-service] & DS[device-service] & RS[alert-rule-service] & MS[metric-service] & AS[alert-service]
    US -- Admin REST API --> KC

    US -- outbox --> T0[(organization.events.v1<br/>user.events.v1)]
    DS -- outbox --> T1[(device.events.v1)]
    RS -- outbox --> T2[(rule.events.v1)]
    MS --> T3[(metrics.raw.v1<br/>key=deviceId)]
    AS -- outbox --> T4[(alert.events.v1)]

    T0 --> DS
    T1 --> RS & MS & AS
    T2 --> AS
    T3 -- storage --> MS
    T3 -- evaluator --> AS
```

There are **no synchronous calls between services**. Each one keeps local read models built from events (event-carried state transfer). So device-service can be down while ingestion, alerting and authorization keep working.

## 4. Security and access model

### 4.1 Identity: Keycloak
- Realm `devicemon` with realm roles **ADMIN**, **CUSTOMER**, **TECHNICIAN** (humans) and **DEVICE_GATEWAY** (technical).
- Clients:
  - `devicemon-web`: public, Authorization Code + PKCE (password grant enabled only for local demos).
  - `devicemon-user-service`: confidential; its service account has only `manage-users`, `view-users`, `query-users` and `view-realm`.
  - `devicemon-ingest-gateway`: confidential; its service account has `DEVICE_GATEWAY`.
- The **role** (`realm_access.roles`) and, for customers, the **organization** (`customer_org_id`) travel in the access token. The token's **`sub` is the user id everywhere** (`app_user.id`, `device_technician.technician_id`). Nothing needs to be looked up to know who the caller is and which company they act for.
- `customer_org_id` is a Keycloak user attribute declared in the realm's user profile as **admin-editable only** and mapped into the token by a protocol mapper. If users could edit it in the account console, they could move themselves into another company.

### 4.2 Authentication: every service, every request
`common` auto-configures every service as an OAuth2 resource server (stateless, no sessions, no CSRF):
- The JWT signature is verified against Keycloak's JWKS (fetched over the internal network, cached). Issuer and expiry are validated against the **public** issuer URL.
- `KeycloakJwtConverter` maps `realm_access.roles` to `ROLE_*` authorities. Keycloak's default roles are ignored.
- The gateway also validates the token (it rejects garbage at the edge), but services **re-validate** (zero trust: the gateway is not the only way into the network).
- Controllers receive a `CurrentUser(id, roles, authenticatedAt)` parameter.

### 4.3 Authorization: two layers
1. **Role (coarse):** `@PreAuthorize` on each endpoint: *is this kind of user allowed to call this operation at all?*
2. **Object (fine):** *may THIS user touch THIS device?* This check sits next to the data:
   - **device-service** owns the truth: `device.customer_org_id` and the `device_technician` table. List queries filter in SQL (`:admin OR customer_org_id = :myOrg OR :me MEMBER OF technicianIds`), so **paging and counts stay correct**.
   - **rule-, metric- and alert-service** use the **device projection** from `device.events` (`device_projection` + `device_projection_technician`, via `common`'s `DeviceProjectionStore`). Lists use a native query filter `device_id IN (ACCESSIBLE_DEVICE_IDS)`; single reads use `checkAccess`. metric-service keeps the same projection in MongoDB (one document per device, technicians embedded) with the same access rule.
   - A device the caller can't see returns **404, not 403**, so device ids can't be probed.

### 4.4 Access matrix

| Operation | ADMIN | CUSTOMER | TECHNICIAN | DEVICE_GATEWAY |
|---|---|---|---|---|
| Register device, assign owner/technicians, (de)activate | ✓ | – | – | – |
| View devices | all | **own organization's** | **assigned** | – |
| Edit device details | ✓ | own org's | – | – |
| Create/edit/delete rules | ✓ | own org's devices | – (read only) | – |
| View rules, metric history, alerts | all | own org's devices | assigned devices | – |
| Manage organizations | ✓ | read own org, list colleagues | – | – |
| Push metrics | ✓ (testing) | – | – | ✓ |
| Create/list users, change role/status | ✓ | – | – | – |
| View/edit own profile (`/users/me`) | ✓ | ✓ | ✓ | – |

### 4.5 Why technician assignments live in the Device aggregate
The assignment table belongs to device-service, and an assignment change bumps the device `version` and is published in the **same snapshot** as the owning organization and status. Every projection therefore applies ownership, assignments and status **atomically and in order** (version-guarded upsert). A separate "assignment service" would need cross-topic ordering to avoid windows where a technician sees a device they were just removed from.

### 4.6 Consistency windows (accepted, documented)
- **Role change:** user-service updates Keycloak and **revokes the user's sessions**. The new role applies from the next token, at most one access-token lifetime later (5 min). If that's too long, shorten `accessTokenLifespan` or add token introspection on sensitive endpoints.
- **Ownership or assignment change:** visible to other services after the device event propagates (about 1 s).
- **User moved to another organization:** like a role change: Keycloak attribute updated, sessions revoked, new org from the next token.
- **Suspended user:** Keycloak account disabled and sessions revoked. Already-issued access tokens expire within 5 min.

## 5. User service

**Data:** `name, email, loginTime, jobTitle, companyName, currencyCode, currencyName, language, activityStatus, role, phoneNumber, customerOrgId` (+ id, version, timestamps).

**Customer organizations** (`customer_organization`: id, name, status) are owned by user-service. Invariant (DB check constraint): a CUSTOMER belongs to exactly one organization, and ADMIN and TECHNICIAN users belong to none. For customers `companyName` is always the organization's name, kept in sync on rename. Deactivating an organization blocks new device assignments; suspending its users is a separate, deliberate admin action.

| Decision | Reason |
|---|---|
| `id` = Keycloak user id | token `sub` maps to the profile directly |
| Credentials only in Keycloak | no password hashes in our DB |
| `role` stored as a **mirror** | listing/filtering users by role; Keycloak + the token stay authoritative, and only user-service changes roles (in Keycloak first) |
| `currencyName` derived from ISO 4217 `currencyCode` (`java.util.Currency`) | the two can never disagree |
| `language` = BCP 47 tag (`en`, `hy-AM`); phone = E.164 | standard, validated formats |
| `activityStatus` ACTIVE / SUSPENDED / INACTIVE | SUSPENDED and INACTIVE disable the Keycloak account and revoke sessions; users are never hard-deleted (audit) |
| `loginTime` from the token's `auth_time` when the UI calls `GET /users/me` after sign-in; monotonic | no Keycloak extension needed. Production upgrade: Keycloak event-listener SPI → Kafka `LOGIN` events, which also captures logins that never reach our API |

**Create user (saga, two systems with no shared transaction):**
1. Validate locally (duplicate email, currency).
2. Create the user in Keycloak with its realm role → get its id.
3. Save the profile and an outbox event in one DB transaction.
4. If step 3 fails → **compensate** by deleting the Keycloak user.

`organization.events.v1` and `user.events.v1` carry only ids, names, role, org and status, with no contact data. device-service uses them to check that a device's `customerOrgId` is an active organization and a `technicianId` an active TECHNICIAN.

## 6. Main flows

### 6.1 Hot path: reading → alert
```mermaid
sequenceDiagram
    participant G as Edge gateway (DEVICE_GATEWAY)
    participant M as metric-service
    participant K as Kafka metrics.raw
    participant A as alert-service
    participant DB as alert_db
    G->>M: POST /api/v1/metrics (Bearer JWT)
    M->>M: verify JWT + role, device ACTIVE (cached projection), clock skew
    M->>K: send(key=deviceId) acks=all
    M-->>G: 202 Accepted
    K->>A: record (one partition per device → sequential)
    A->>DB: BEGIN; device_projection FOR SHARE; rules FOR SHARE
    A->>DB: high-water mark check; open/close alert; outbox event; COMMIT
```

### 6.2 Customer reads alerts
`GET /api/v1/alerts`: gateway verifies the JWT, then alert-service verifies it again and checks `hasAnyRole`. It runs a native query with `device_id IN (devices owned by or assigned to :me)` and returns a page of only that user's alerts.

## 7. Correctness guarantees (unchanged core)

| Problem | Solution |
|---|---|
| Dual write (DB committed, event lost) | Transactional outbox in every writer (`common`) |
| Re-delivered or reordered snapshots | Version-guarded upserts in every projection |
| Concurrent evaluation of one device | `metrics.raw` keyed by `deviceId` |
| Duplicate or late readings reopening alerts | Per-rule high-water mark, same TX as the alert change |
| Rule disabled or device deactivated during evaluation | Row locks (`FOR SHARE` vs upsert) serialize them |
| One open alert per rule | Partial unique index `WHERE status = 'OPEN'` |
| Poison messages | Retry with back-off → `<topic>.DLT` |
| Lost updates in CRUD | `@Version` + `ETag`/`If-Match` → 409 |

## 8. Kafka topics

| Topic | Key | Partitions | Policy |
|---|---|---|---|
| `organization.events.v1` | organizationId | 3 | compact |
| `user.events.v1` | userId | 3 | compact |
| `device.events.v1` | deviceId | 6 | compact |
| `rule.events.v1` | ruleId | 6 | compact + tombstone |
| `metrics.raw.v1` | deviceId | 12 | 3-day retention |
| `alert.events.v1` | deviceId | 6 | delete |

## 9. API (gateway :8090)

| Method | Path | Roles |
|---|---|---|
| POST/GET | `/api/v1/organizations` | ADMIN |
| GET | `/api/v1/organizations/{id}` · `/{id}/users` | ADMIN, members |
| PUT | `/api/v1/organizations/{id}` · `/{id}/status` | ADMIN |
| POST | `/api/v1/users` | ADMIN |
| GET | `/api/v1/users?role=&customerOrgId=&status=&q=` | ADMIN |
| GET/PUT | `/api/v1/users/me` | any user |
| GET | `/api/v1/users/{id}` | ADMIN, self, org colleague |
| PUT | `/api/v1/users/{id}` | ADMIN or self |
| PUT | `/api/v1/users/{id}/role` (role + customerOrgId) · `/status` | ADMIN (not self) |
| POST | `/api/v1/devices` | ADMIN |
| GET | `/api/v1/devices[/{id}]` | scoped |
| PUT | `/api/v1/devices/{id}` | ADMIN, owning org |
| PUT | `/api/v1/devices/{id}/organization` | ADMIN |
| PUT/DELETE | `/api/v1/devices/{id}/technicians/{technicianId}` | ADMIN |
| POST | `/api/v1/devices/{id}/deactivate` · `/activate` | ADMIN |
| POST/PUT/DELETE | `/api/v1/rules[/{id}]` | ADMIN, owning org |
| GET | `/api/v1/rules[/{id}]` | scoped |
| POST | `/api/v1/metrics` · `/metrics/batch` | DEVICE_GATEWAY, ADMIN |
| GET | `/api/v1/devices/{id}/metrics` | scoped |
| GET | `/api/v1/alerts[/{id}]` | scoped |

## 10. Failure modes

| Failure | Behaviour |
|---|---|
| Keycloak down | Existing tokens keep working (JWKS cached in services). New logins and user admin fail. Run Keycloak HA (≥2 nodes, Postgres, Infinispan) in production |
| Kafka down | Ingest returns 503 (client retries); CRUD continues, outbox queues events |
| user-service down | Logins still work (Keycloak); device-service validates assignments from its user projection |
| device-service down | Ingest, alerting and authorization keep working from projections |
| alert_db down | Evaluation pauses, Kafka buffers, nothing lost |

## 11. Observability

### 11.1 Distributed tracing
Micrometer Tracing with the **OpenTelemetry bridge**, **W3C `traceparent`** propagation and **OTLP** export (Jaeger locally at http://localhost:16686; in production an OpenTelemetry Collector with tail sampling → Tempo or Jaeger).

One ingest request becomes **one trace across five hops**:
```
api-gateway  POST /api/v1/metrics                        (starts or continues the client's traceparent)
└─ metric-service  http post /api/v1/metrics
   └─ metrics.raw.v1 send                                 (Kafka producer observation → traceparent header)
      └─ alert-service  metrics.raw.v1 receive            (Kafka listener observation)
         └─ alert evaluation                              (custom observation: metric.name, device.id)
            └─ outbox publish alert.events.v1             (trace restored from outbox_event.trace_parent)
               └─ alert.events.v1 send                    (→ next consumer, e.g. notification-service)
```

| Concern | How |
|---|---|
| HTTP propagation | Spring MVC/WebFlux and RestClient observations (gateway → services; user-service → Keycloak admin calls) |
| Kafka propagation | `spring.kafka.template/listener.observation-enabled=true`: `traceparent` in record headers |
| **Outbox gap** | The relay publishes later on another thread, which would break the trace. `OutboxWriter` stores the current `traceparent` in `outbox_event.trace_parent`; `OutboxRelay` publishes inside a span continuing it (`TraceContextCarrier` in `common`) |
| Noise | `ObservationPredicate` drops the relay's 500 ms polling spans |
| Who called | Request span tagged with `enduser.id`, `enduser.role` and `enduser.customer_org_id` (ids only, no PII) |
| Logs ↔ traces | Spring Boot adds `traceId`/`spanId` to every log line, so a log line jumps straight to its trace |
| Sampling | `TRACING_SAMPLING_PROBABILITY` (1.0 locally, ~0.1 in production, or tail sampling that keeps all errors and slow traces) |
| Known limit | Batch listeners (metric storage) aren't observed per record; JDBC statements aren't spans (add `datasource-micrometer` if needed); MongoDB commands in metric-service are (`MongoTracingConfig`) |

### 11.2 Metrics and health
Prometheus metrics, health probes, `alerts.evaluation.lag` (SLO), `alert.evaluation` timer, consumer lag alarms, authorization denials (403/404 rates) per service.

## 12. Roadmap

**Scale**
- MongoDB sharding of `metrics` by device id, once one replica set can't keep up with ingestion
- KEDA autoscaling of consumers on Kafka consumer lag

**Reliability and contracts**
- Debezium CDC instead of the polling outbox relay (it can carry `trace_parent` as a header)
- Avro + Schema Registry for event contracts

**Product**
- notification-service: `alert.events` → email / Slack / SMS to the device organization's users, in each user's `language`
- Organization-level admin role (a customer manages its own users)
- Maintenance log for technicians (fixes performed), if the business needs it in the system
- Time-boxed technician assignments

**Security**
- Audience (`aud`) validation per service
- mTLS between services (service mesh)
- Rate limiting at the gateway

## 13. Trade-offs
- **Polyrepo:** independent ownership, releases and CI, at the cost of version management for shared libraries and cross-repo changes needing several PRs. Mitigated by keeping the shared surface small (event-contracts plus an infrastructure-only starter) and strictly additive.
- **Local authorization projections:** fast, resilient and no runtime coupling, but access changes are eventually consistent (about 1 s). The alternative, a central policy service (OPA, OpenFGA), adds a network hop to every request; it becomes worth it when access rules get more complex (organisations, delegation, time-boxed access).
- **Role in the token:** no lookup per request, but changes apply on token refresh. Mitigated by short token lifetime and session revocation.

## 14. Code conventions
Every service uses the same package layout under `com.devicemon.<service>`: `controller` (REST endpoints), `dto` (request/response records and commands), `service` (use cases, transactions, access checks), `repository` (Spring Data JPA interfaces and JDBC stores), `entity` (JPA entities), `enums` (enums such as `DeviceType`, `AlertStatus`, `CloseReason`, `ActivityStatus`), `listener` (Kafka consumers), `config`, plus `client` (user-service's Keycloak Admin API client) and `exception` where needed. Dependencies point one way: controller/listener → service → repository/entity.

Lombok in all services and `common` (not in `event-contracts`, which stays dependency-free records): `@RequiredArgsConstructor` for constructor injection, `@Slf4j` for logging, `@Getter` + `@NoArgsConstructor(access = PROTECTED)` on JPA entities. `@Data`, `@Setter` and `@EqualsAndHashCode` are compile errors (`lombok.config`): entities change state only through domain methods, and generated equals/hashCode breaks Hibernate proxies. DTOs and events are Java records.

## 15. Testing
- `event-contracts`: operator boundaries and float tolerance.
- `common`: Keycloak role mapping, `CurrentUser` and `customer_org_id` extraction.
- `device-service`: visibility rules (organization members, other organizations, technicians, unassigned devices), role matrix at the HTTP layer (`@WebMvcTest` + `jwt()`).
- `user-service`: monotonic login time, role + organization invariant, ISO 4217 validation.
- `alert-service`: evaluator unit tests + the spec scenario on real Kafka/Postgres (Testcontainers).
- `infra/scripts/demo.sh`: end to end through the gateway with real Keycloak tokens for all roles.
