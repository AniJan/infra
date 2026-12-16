# Technical exam response: Device Monitoring & Alerting

Ani Janamyan · [github.com/AniJan](https://github.com/AniJan) · December 2026

The solution is DeviceMon, a backend built as six Spring Boot 3 microservices (Java 21) connected through Kafka; the code is at [github.com/AniJan/infra](https://github.com/AniJan/infra) and the eight repositories listed below. It implements every part of the task: device management, metric ingestion, alert rules, and alert instances that open and close automatically, including the task's example scenario. On top of that it adds role-based access through Keycloak, distributed tracing and a one-command local start.

## Repositories

The code is split into nine repositories: two shared libraries, six services and one for the local platform. Start with **infra**: its [README](README.md) and [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) describe the whole system.

| Repository | Kind | What it holds |
| --- | --- | --- |
| [infra](https://github.com/AniJan/infra) | platform | Docker Compose for Kafka, PostgreSQL, MongoDB, Keycloak and Jaeger; start, stop and demo scripts; architecture document |
| [event-contracts](https://github.com/AniJan/event-contracts) | library 1.1.0 | Kafka topic names and versioned event records shared by all services |
| [common](https://github.com/AniJan/common) | library 1.1.0 | Spring Boot starter: Keycloak JWT security, device access model, transactional outbox, Kafka retry and dead-letter topics, tracing, RFC 7807 errors, OpenAPI |
| [user-service](https://github.com/AniJan/user-service) | service :8085 | Customer organizations and user profiles; creates and updates users in Keycloak |
| [device-service](https://github.com/AniJan/device-service) | service :8081 | Devices, their owning organization and technician assignments |
| [alert-rule-service](https://github.com/AniJan/alert-rule-service) | service :8082 | Threshold rules per device and metric |
| [metric-service](https://github.com/AniJan/metric-service) | service :8083 | Metric ingestion and raw history (MongoDB time series) |
| [alert-service](https://github.com/AniJan/alert-service) | service :8084 | Rule evaluation; opens and closes alerts |
| [api-gateway](https://github.com/AniJan/api-gateway) | gateway :8090 | Single entry point, token check at the edge, routing |

## Requirements coverage

Every requirement of the task is implemented; rows marked *Added* go beyond the task.

| Requirement | How it is implemented | Service |
| --- | --- | --- |
| Devices: name, type (SENSOR, GATEWAY, CONTROLLER), location, free attributes, status (ACTIVE, INACTIVE) | REST create, read, update, activate, deactivate, list with filters and paging; attributes stored as indexed JSONB; optimistic locking on updates | device-service |
| Metrics: device, name, value, timestamp | Single and batch ingestion (up to 1,000 readings, partial success reported per item); unknown or inactive devices and future timestamps rejected; history query by device, metric and time range | metric-service |
| Alert rules: device, metric, GREATER\_THAN / LESS\_THAN / EQUALS, threshold, severity (LOW to CRITICAL), enabled | REST create, read, update (including enabled), delete, list; rules only for devices the caller may manage | alert-rule-service |
| Alerts open automatically | Each reading is evaluated against the device's enabled rules; a breach opens one alert per rule, never a duplicate | alert-service |
| Alerts close automatically | The first reading back within the threshold closes the alert; disabling or deleting the rule, or deactivating the device, also closes it, each with a recorded reason | alert-service |
| Alert instance records: device, rule, metric name, trigger value, severity at trigger, opened and closed time, status OPEN or CLOSED | All stored, plus the rule's operator and threshold at trigger time, the close reason and the value that closed it; list and filter by status, device, rule and severity | alert-service |
| *Added:* users and roles | Admin, Customer (an organization's users) and Technician, authenticated by Keycloak; each sees only the devices they may | user-service, all |
| *Added:* operations | Distributed tracing in Jaeger, Prometheus metrics, health checks, OpenAPI and Swagger UI on every service | all |

## The task's example scenario

The scenario runs end to end through the API gateway; `./scripts/demo.sh` in infra runs it automatically with every role. By hand, after `./scripts/start.sh`:

```bash
cd infra
API=http://localhost:8090/api/v1; JSON='Content-Type: application/json'
ADMIN="Authorization: Bearer $(./scripts/token.sh admin)"     # operator
SENSOR="Authorization: Bearer $(./scripts/token.sh ingest)"   # device gateway (machine client)

# 1. Register the device
DEVICE_ID=$(curl -s -X POST $API/devices -H "$ADMIN" -H "$JSON" \
  -d '{"name":"Warehouse-A Temp Sensor","type":"SENSOR","location":"Building 3","attributes":{"serialNumber":"SN-00123"}}' | jq -r .id)
sleep 2   # other services learn about the device through Kafka

# 2. Rule: temperature > 80.0 -> HIGH
curl -s -X POST $API/rules -H "$ADMIN" -H "$JSON" \
  -d "{\"deviceId\":\"$DEVICE_ID\",\"metricName\":\"temperature\",\"operator\":\"GREATER_THAN\",\"threshold\":80.0,\"severity\":\"HIGH\"}" | jq

# 3. temperature = 87.3 -> an alert opens
curl -s -X POST $API/metrics -H "$SENSOR" -H "$JSON" \
  -d "{\"deviceId\":\"$DEVICE_ID\",\"metricName\":\"temperature\",\"value\":87.3,\"timestamp\":\"2026-03-20T10:15:00Z\"}"
sleep 2; curl -s "$API/alerts?deviceId=$DEVICE_ID" -H "$ADMIN" | jq   # status OPEN, triggerValue 87.3, severity HIGH

# 4. temperature = 75.0 -> the alert closes
curl -s -X POST $API/metrics -H "$SENSOR" -H "$JSON" \
  -d "{\"deviceId\":\"$DEVICE_ID\",\"metricName\":\"temperature\",\"value\":75.0,\"timestamp\":\"2026-03-20T10:16:00Z\"}"
sleep 2; curl -s "$API/alerts?deviceId=$DEVICE_ID" -H "$ADMIN" | jq   # status CLOSED, closeReason RECOVERED
```

The same scenario is an automated integration test in alert-service, on real Kafka and PostgreSQL started by Testcontainers.

## Architecture at a glance

Services never call each other: they share data through Kafka.

```mermaid
flowchart TB
    C["Users and device gateways<br/><small>web clients, scripts, edge collectors</small>"] -- login --> KC["Keycloak<br/><small>tokens with role and organization</small>"]
    C -- requests with a token --> GW["API gateway :8090<br/><small>checks the token, routes</small>"]
    GW --> US["user-service :8085<br/>PostgreSQL"]
    GW --> DS["device-service :8081<br/>PostgreSQL"]
    GW --> RS["alert-rule-service :8082<br/>PostgreSQL"]
    GW --> MS["metric-service :8083<br/>MongoDB"]
    GW --> AS["alert-service :8084<br/>PostgreSQL"]
    US & DS & RS & MS & AS <-- publish, consume --> K[["Kafka<br/><small>organization · user · device · rule · metrics.raw · alert events</small>"]]
```

Every request passes the gateway and is checked again by the service. Services publish each change to Kafka and keep local copies of the data they need from others, so none of them calls another at runtime.

## Key design decisions

| Decision | Why | Trade-off |
| --- | --- | --- |
| Microservices, each with its own database and the only writer of its data | Each part scales, fails and is deployed on its own; ingestion load never slows device management | More moving parts than a monolith; data is shared through events |
| No synchronous calls between services: Kafka events, plus local read models (projections) of other services' data | A service keeps working when another is down; no call chains | About one second of eventual consistency between services |
| Transactional outbox for every published event | A database change and its event are committed together, so no event is lost or sent for a rolled-back change | A relay polls the outbox; events leave a fraction of a second later |
| Readings go straight to Kafka (`acks=all`), stored and evaluated by two independent consumer groups | Once ingestion returns 202 the reading is durable; slow storage never delays alerting | Evaluation is asynchronous, not in the request |
| Exactly one open alert per rule, enforced by a partial unique index, row locks and a per-rule high-water mark | Duplicate or out-of-order deliveries cannot open twice or close the wrong alert | Evaluation of one rule is serialized |
| MongoDB time-series collection for raw readings, PostgreSQL elsewhere | Readings are append-only and high volume: compressed per device and metric, expired after 30 days, sharded by device later | Two database technologies to operate |
| Shared libraries published as versioned Maven artifacts (event-contracts, common) | Contracts and security are identical in every service and change deliberately | A library change needs a release and a version bump in each service |

The full reasoning, failure scenarios and quality attributes are in [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

## Security

Keycloak issues the tokens; the role and the customer organization travel in the token, and every service checks both, not only the gateway. A device the caller may not see answers 404, so its existence is not revealed.

| Role | Devices visible | Can change |
| --- | --- | --- |
| Admin | All | Everything: organizations, users, devices, assignments, rules |
| Customer | Devices of the user's organization | Alert rules of those devices |
| Technician | Devices assigned to the technician | Nothing: read-only, fixes are done on site |
| Device gateway (machine client) | None | Only sends metric readings |

The organization id is a Keycloak user attribute that only admins can edit, so users cannot move themselves into another organization. Changing a user's role, organization or status logs that user out at once.

## How to run and try it

You need Docker Desktop (8 GB memory for Docker), JDK 21, Maven 3.9, and a bash shell with curl and jq (on Windows, Git Bash). One script builds everything, starts the whole platform and waits until it is healthy, usually in 2 to 3 minutes.

```bash
mkdir devicemon && cd devicemon
for r in event-contracts common user-service device-service alert-rule-service metric-service alert-service api-gateway infra; do
  git clone https://github.com/AniJan/$r.git
done
cd infra
./scripts/start.sh     # build, start all containers, print the URLs
./scripts/demo.sh      # the task's scenario with every role
./scripts/stop.sh      # stop (--clean also deletes the data)
```

The demo registers a device, creates a rule `temperature GREATER_THAN 80`, sends 87.3 (an alert opens) and then 75.0 (it closes), and shows what each role can and cannot see.

| What | Where |
| --- | --- |
| API gateway | http://localhost:8090/api/v1 |
| Swagger UI per service | http://localhost:8081/swagger-ui.html to :8085; paste a token from `./scripts/token.sh admin` into Authorize |
| Traces | http://localhost:16686 (Jaeger) |
| Keycloak console | http://localhost:8180, admin / admin |

| Demo user | Password | Role |
| --- | --- | --- |
| admin@devicemon.local | Admin#123456 | Admin |
| customer@acme.local | Customer#123456 | Customer, Acme |
| carla@acme.local | Carla#123456 | Customer, Acme |
| tech@devicemon.local | Tech#123456 | Technician |
| other@globex.local | Other#123456 | Customer, Globex (sees none of Acme's devices) |

These credentials exist only in the local setup.

## Assumptions and next steps

Where the task was silent, these choices were made; each is easy to change.

- A customer is an organization with several users, so devices belong to an organization, not to one person.
- Technicians are read-only: they see their assigned devices, rules and alerts, and repair devices on site.
- One open alert per rule at a time; it closes on the first reading back within the threshold, with no hysteresis or minimum duration.
- EQUALS compares with a tolerance of 1e-9, because readings are floating-point numbers.
- A reading is evaluated in the order of its timestamp per rule; a reading older than the last one evaluated for that rule is stored but does not change the alert.
- Readings from unknown or inactive devices, or with a timestamp more than 5 minutes in the future, are rejected.
- Raw readings are kept for 30 days.

Next steps for production: notifications for alerts (email, Slack, SMS) in each user's language, Kubernetes deployment with autoscaling on Kafka consumer lag, Debezium instead of the polling outbox relay, Avro with a schema registry, rate limiting at the gateway, and pre-computed 1-minute and 1-hour aggregates for dashboards.
