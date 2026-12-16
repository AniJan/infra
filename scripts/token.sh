#!/usr/bin/env bash
# Usage: ./scripts/token.sh admin|customer|carla|tech|other|ingest   -> prints an access token
set -euo pipefail
KC=${KC:-http://localhost:8180/realms/devicemon/protocol/openid-connect/token}
case "${1:-admin}" in
  admin)    U=admin@devicemon.local    P='Admin#123456' ;;
  customer) U=customer@acme.local      P='Customer#123456' ;;
  carla)    U=carla@acme.local         P='Carla#123456' ;;
  tech)     U=tech@devicemon.local     P='Tech#123456' ;;
  other)    U=other@globex.local       P='Other#123456' ;;
  ingest)
    curl -sf "$KC" -d grant_type=client_credentials -d client_id=devicemon-ingest-gateway \
         -d client_secret=change-me-ingest-secret | jq -r .access_token
    exit 0 ;;
  *) echo "unknown user $1" >&2; exit 1 ;;
esac
# Password grant is enabled on devicemon-web for local demos only; the UI uses Authorization Code + PKCE.
curl -sf "$KC" -d grant_type=password -d client_id=devicemon-web -d username="$U" --data-urlencode password="$P" \
  | jq -r .access_token
