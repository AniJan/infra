#!/usr/bin/env bash
# End-to-end scenario through the gateway: organizations, roles, alerting, tracing. Needs curl + jq.
set -euo pipefail
cd "$(dirname "$0")"
API=${API:-http://localhost:8090/api/v1}
say()  { printf '\n\033[1m== %s\033[0m\n' "$*"; }
call() { local tok=$1; shift; curl -s -H "Authorization: Bearer $tok" -H 'Content-Type: application/json' "$@"; }
code() { local tok=$1; shift; curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $tok" -H 'Content-Type: application/json' "$@"; }
now()  { date -u +%Y-%m-%dT%H:%M:%SZ; }
ago()  { date -u -d "-$1 sec" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -v-"$1"S +%Y-%m-%dT%H:%M:%SZ; }

ADMIN=$(./token.sh admin); CARL=$(./token.sh customer); CARLA=$(./token.sh carla)
TECH=$(./token.sh tech);   OTHER=$(./token.sh other);   INGEST=$(./token.sh ingest)
ACME=aaaaaaaa-0000-4000-8000-000000000001
TECH_ID=33333333-3333-4333-8333-333333333333

say "0. Carl's profile (records loginTime) and the token's organization claim"
call "$CARL" "$API/users/me" | jq '{name, role, customerOrgId, companyName, currencyName, language, loginTime}'
echo "$CARL" | cut -d. -f2 | tr '_-' '/+' | base64 -d 2>/dev/null | jq '{sub, realm_roles: .realm_access.roles, customer_org_id}' || true

say "1. Organization Acme Logistics and its members (Carl sees his colleagues)"
call "$CARL" "$API/organizations/$ACME/users" | jq -c '.content[] | {name, email}'

say "2. ADMIN registers a device for Acme and assigns technician Tigran"
DEVICE_ID=$(call "$ADMIN" -X POST "$API/devices" -d "{
  \"name\": \"Warehouse-A Temp Sensor\", \"type\": \"SENSOR\", \"location\": \"Building 3\",
  \"attributes\": {\"serialNumber\": \"SN-00123\", \"vendor\": \"Acme\"}, \"customerOrgId\": \"$ACME\"}" | jq -r .id)
call "$ADMIN" -X PUT "$API/devices/$DEVICE_ID/technicians/$TECH_ID" | jq -c '{id, customerOrgId, technicianIds}'
sleep 3   # device snapshot reaches the projections in rule/metric/alert services

say "3. Visibility"
echo "Carl  (Acme)        sees $(call "$CARL"  "$API/devices" | jq '.page.totalElements') device(s)"
echo "Carla (Acme)        sees $(call "$CARLA" "$API/devices" | jq '.page.totalElements') device(s)  <- same organization"
echo "Tigran (technician) sees $(call "$TECH"  "$API/devices" | jq '.page.totalElements') device(s)  <- assigned"
echo "Olga  (Globex) GET device -> HTTP $(code "$OTHER" "$API/devices/$DEVICE_ID")  <- 404, existence not disclosed"

say "4. Carla creates rule temperature > 80 (HIGH); the technician may not (read-only)"
RULE_BODY="{\"deviceId\":\"$DEVICE_ID\",\"metricName\":\"temperature\",\"operator\":\"GREATER_THAN\",\"threshold\":80.0,\"severity\":\"HIGH\"}"
echo "technician POST rule -> HTTP $(code "$TECH" -X POST "$API/rules" -d "$RULE_BODY")"
RULE_ID=$(call "$CARLA" -X POST "$API/rules" -d "$RULE_BODY" | jq -r .id)
echo "rule $RULE_ID created by Carla; Carl sees it too: $(call "$CARL" "$API/rules/$RULE_ID" | jq -r .metricName)"
sleep 2

say "5. Edge gateway (service account) sends temperature = 87.3"
echo "Carl POST metric -> HTTP $(code "$CARL" -X POST "$API/metrics" -d "{\"deviceId\":\"$DEVICE_ID\",\"metricName\":\"temperature\",\"value\":1,\"timestamp\":\"$(now)\"}")  (only DEVICE_GATEWAY/ADMIN)"
TRACE_ID=$(openssl rand -hex 16)
curl -s -H "Authorization: Bearer $INGEST" -H 'Content-Type: application/json' \
     -H "traceparent: 00-$TRACE_ID-$(openssl rand -hex 8)-01" \
     -X POST "$API/metrics" -d "{\"deviceId\":\"$DEVICE_ID\",\"metricName\":\"temperature\",\"value\":87.3,\"timestamp\":\"$(ago 60)\"}" | jq -c .
sleep 3

say "6. Alert is OPEN for Acme users and the technician, invisible to Globex"
call "$CARL" "$API/alerts?ruleId=$RULE_ID" | jq -c '.content[] | {status, triggerValue, severity, openedAt}'
echo "technician sees $(call "$TECH" "$API/alerts?deviceId=$DEVICE_ID" | jq '.page.totalElements') alert(s)"
echo "Olga (Globex) sees $(call "$OTHER" "$API/alerts" | jq '.page.totalElements') alert(s)"

say "7. temperature = 75.0 closes the alert"
call "$INGEST" -X POST "$API/metrics" -d "{\"deviceId\":\"$DEVICE_ID\",\"metricName\":\"temperature\",\"value\":75.0,\"timestamp\":\"$(now)\"}" | jq -c .
sleep 3
call "$CARL" "$API/alerts?ruleId=$RULE_ID" | jq -c '.content[] | {status, closeReason, closeValue, closedAt}'

say "8. ADMIN creates organization Initech and a CUSTOMER user in it"
ORG=$(call "$ADMIN" -X POST "$API/organizations" -d '{"name":"Initech"}' | jq -r .id)
call "$ADMIN" -X POST "$API/users" -d "{
  \"email\": \"peter@initech.local\", \"initialPassword\": \"ChangeMe#2026!\", \"role\": \"CUSTOMER\",
  \"customerOrgId\": \"$ORG\", \"name\": \"Peter Gibbons\", \"jobTitle\": \"Engineer\",
  \"currencyCode\": \"USD\", \"language\": \"en\", \"phoneNumber\": \"+12025550199\"}" \
  | jq '{id, name, role, customerOrgId, companyName, currencyName}'

say "9. Distributed trace of the 87.3 reading (gateway -> metric-service -> Kafka -> alert-service -> outbox -> alert.events)"
echo "open http://localhost:16686/trace/$TRACE_ID"
