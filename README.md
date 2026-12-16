# infra

Runtime glue for the DeviceMon platform: local orchestration, Keycloak realm, Kafka topics, scripts, docs.

* **Technical exam response** (what was built and how to try it): [`SOLUTION.md`](SOLUTION.md)
* Architecture and trade-offs: [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md)

## Repositories
| Repo | What |
|---|---|
| `event-contracts` | Event payloads + topic names (versioned library) |
| `common` | Spring Boot starter: Keycloak security, device access model, outbox, Kafka DLT, errors |
| `user-service` (8085) | Customer organizations, users and roles (Keycloak admin) |
| `device-service` (8081) | Devices, owning organization, technician assignments |
| `alert-rule-service` (8082) | Alert rules |
| `metric-service` (8083) | Ingestion + history |
| `alert-service` (8084) | Evaluation + alert instances |
| `api-gateway` (8090) | Edge routing + JWT check |

## Quick start
```bash
mkdir devicemon && cd devicemon
for r in event-contracts common user-service device-service alert-rule-service metric-service alert-service api-gateway infra; do
  git clone git@github.com:AniJan/$r.git
done
cd infra
./scripts/start.sh                 # build all (JDK 21 + Maven), start all containers, wait until healthy, print URLs
./scripts/demo.sh                  # full scenario with all roles (needs curl + jq)
./scripts/stop.sh                  # stop (--clean also deletes all data)
```
`./scripts/start.sh --no-build` restarts without the Maven build. Postgres is published on host port **5433**
(a local PostgreSQL often uses 5432); choose another with `POSTGRES_PORT=5434 ./scripts/start.sh`.
MongoDB (metric-service storage) is on **27017**; if that is taken, use `MONGO_PORT=27018 ./scripts/start.sh`.

## URLs
| What | URL |
|---|---|
| API gateway | http://localhost:8090/api/v1 |
| Swagger UI | http://localhost:8081/swagger-ui.html (device) · :8082 (alert-rule) · :8083 (metric) · :8084 (alert) · :8085 (user) |
| Keycloak console | http://localhost:8180 (admin / admin) |
| Jaeger traces | http://localhost:16686 |

In Swagger UI click **Authorize** and paste the output of `./scripts/token.sh admin` (tokens live 5 minutes).

## Demo accounts (Keycloak realm `devicemon`, http://localhost:8180)
| User | Password | Role |
|---|---|---|
| admin@devicemon.local | Admin#123456 | ADMIN |
| customer@acme.local | Customer#123456 | CUSTOMER, org **Acme Logistics** |
| carla@acme.local | Carla#123456 | CUSTOMER, org **Acme Logistics** (sees the same devices) |
| tech@devicemon.local | Tech#123456 | TECHNICIAN |
| other@globex.local | Other#123456 | CUSTOMER, org **Globex** (sees nothing of Acme) |
| client `devicemon-ingest-gateway` | secret `change-me-ingest-secret` | DEVICE_GATEWAY |

`./scripts/token.sh customer` prints a bearer token for manual `curl` calls.

Local builds take `event-contracts` and `common` from `~/.m2` (installed by `build-all.sh`). GitHub Packages is used only
in CI, through the Maven profile `github-packages` (`mvn -Pgithub-packages -Dgithub.owner=<org> …`).

All secrets here are **local-development values**. In other environments they come from a secret store
(Vault / Kubernetes Secrets) and the realm is managed by Terraform (keycloak provider).
