#!/usr/bin/env bash
# Local equivalent of the CI pipelines: install the shared libraries into ~/.m2, then package
# every service (Dockerfiles copy target/app.jar). Run from infra/: ./scripts/build-all.sh
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
SKIP_TESTS=${SKIP_TESTS:-true}

for lib in event-contracts common; do
  echo "==> install $lib"
  (cd "$ROOT/$lib" && mvn -q -B install -DskipTests="$SKIP_TESTS")
done
for svc in user-service device-service alert-rule-service metric-service alert-service api-gateway; do
  echo "==> package $svc"
  (cd "$ROOT/$svc" && mvn -q -B package -DskipTests="$SKIP_TESTS")
done
echo "Done. Next: docker compose up --build -d"
