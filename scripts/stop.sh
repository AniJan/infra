#!/usr/bin/env bash
# Stop the platform.  ./scripts/stop.sh          keep data
#                     ./scripts/stop.sh --clean  delete all data (fresh Keycloak realm import next start)
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ "${1:-}" == "--clean" ]]; then
  docker compose down -v
else
  docker compose down
fi
