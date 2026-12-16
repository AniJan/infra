#!/usr/bin/env bash
# One command to build and run the whole DeviceMon platform locally.
#   ./scripts/start.sh               build everything, start all containers, wait until healthy
#   ./scripts/start.sh --no-build    skip the Maven build (images are rebuilt from existing jars)
#   POSTGRES_PORT=5434 ./scripts/start.sh   Postgres host port (default 5433)
#   MONGO_PORT=27018 ./scripts/start.sh     MongoDB host port (default 27017)
set -euo pipefail
cd "$(dirname "$0")/.."

for tool in docker curl; do
  command -v "$tool" >/dev/null || { echo "Missing required tool: $tool" >&2; exit 1; }
done

if [[ "${1:-}" != "--no-build" ]]; then
  command -v mvn >/dev/null || { echo "Missing required tool: mvn (Maven 3.9+, JDK 21)" >&2; exit 1; }
  ./scripts/build-all.sh
fi

echo "==> docker compose up"
docker compose up --build -d

echo "==> waiting for services (first start takes 1-3 minutes)"
wait_for() {
  local name=$1 port=$2
  for _ in $(seq 1 90); do
    if curl -fs "http://localhost:$port/actuator/health" >/dev/null 2>&1; then
      printf '   %-20s UP\n' "$name"
      return 0
    fi
    sleep 2
  done
  printf '   %-20s NOT READY  ->  docker compose logs %s\n' "$name" "$name"
  return 1
}
failed=0
wait_for user-service       8085 || failed=1
wait_for device-service     8081 || failed=1
wait_for alert-rule-service 8082 || failed=1
wait_for metric-service     8083 || failed=1
wait_for alert-service      8084 || failed=1
wait_for api-gateway        8090 || failed=1

cat <<'URLS'

DeviceMon is running.

  API gateway        http://localhost:8090/api/v1
  Swagger UI         http://localhost:8081/swagger-ui.html   device-service
                     http://localhost:8082/swagger-ui.html   alert-rule-service
                     http://localhost:8083/swagger-ui.html   metric-service
                     http://localhost:8084/swagger-ui.html   alert-service
                     http://localhost:8085/swagger-ui.html   user-service
  Keycloak console   http://localhost:8180                   admin / admin
  Jaeger traces      http://localhost:16686

  Token for Swagger "Authorize":  ./scripts/token.sh admin   (or customer | carla | tech | other | ingest)
  Full scenario:                  ./scripts/demo.sh
  Stop:                           ./scripts/stop.sh          (--clean also deletes all data)
URLS
exit $failed
