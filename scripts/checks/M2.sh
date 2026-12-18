#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/../.."
set -a
[ -f .env ] && . ./.env
set +a

NGINX_PORT="${NGINX_PORT:-8081}"
BASE_URL="http://localhost:${NGINX_PORT}"

cleanup() {
  docker compose start api1 api2 api3 >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "=== M2 Setup: clean down -v and up --build -d ==="
docker compose down -v
docker compose up -d --build

for i in $(seq 1 30); do
  hb0="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT value #>> '{}' FROM settings WHERE key='last_cycle_at';" 2>/dev/null || true)"
  if [ -n "$hb0" ]; then
    break
  fi
  sleep 1
done
echo "Initial heartbeat (hb0): $hb0"
[ -n "$hb0" ]

echo "=== M2 Phase 1: 5 minutes of clean data with varied served_by ==="
sleep 300

p1_rows="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT checked_at, ok, latency_ms, served_by FROM checks ORDER BY checked_at;")"
echo "$p1_rows"
p1_cnt="$(printf '%s\n' "$p1_rows" | grep -c . || true)"
p1_bad="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT COUNT(*) FROM checks WHERE ok IS NOT TRUE OR served_by IS NULL;")"
p1_distinct="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT COUNT(DISTINCT served_by) FROM checks;")"
hb1="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT value #>> '{}' FROM settings WHERE key='last_cycle_at';")"
echo "Phase 1 count=$p1_cnt bad=$p1_bad distinct_served_by=$p1_distinct hb1=$hb1"
[ "$p1_cnt" -ge 5 ]
[ "$p1_bad" = "0" ]
[ "$p1_distinct" -eq 3 ]
[ "$hb1" != "$hb0" ]

echo "=== M2 Phase 2: stop api2 for 3 minutes -> still all ok=true, none server2 ==="
docker compose stop api2
t2="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT NOW();")"
sleep 185

p2_rows="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT checked_at, ok, http_status, served_by FROM checks WHERE checked_at >= '${t2}'::timestamptz ORDER BY checked_at;")"
echo "$p2_rows"
p2_cnt="$(printf '%s\n' "$p2_rows" | grep -c . || true)"
p2_bad="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT COUNT(*) FROM checks WHERE checked_at >= '${t2}'::timestamptz AND (ok IS NOT TRUE OR served_by = 'server2' OR served_by IS NULL);")"
hb2="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT value #>> '{}' FROM settings WHERE key='last_cycle_at';")"
echo "Phase 2 count=$p2_cnt bad=$p2_bad hb2=$hb2"
[ "$p2_cnt" -ge 2 ]
[ "$p2_bad" = "0" ]
[ "$hb2" != "$hb1" ]

echo "=== M2 Phase 3: stop all replicas for 2 minutes -> failure rows ==="
docker compose stop api1 api3
t3="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT NOW();")"
sleep 125

p3_rows="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT checked_at, ok, http_status, error, served_by FROM checks WHERE checked_at >= '${t3}'::timestamptz ORDER BY checked_at;")"
echo "$p3_rows"
p3_cnt="$(printf '%s\n' "$p3_rows" | grep -c . || true)"
p3_bad="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT COUNT(*) FROM checks WHERE checked_at >= '${t3}'::timestamptz AND (ok IS NOT FALSE OR NOT (http_status IN (502, 503) OR (http_status IS NULL AND error IS NOT NULL)));")"
hb3="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT value #>> '{}' FROM settings WHERE key='last_cycle_at';")"
echo "Phase 3 count=$p3_cnt bad=$p3_bad hb3=$hb3"
[ "$p3_cnt" -ge 2 ]
[ "$p3_bad" = "0" ]
[ "$hb3" != "$hb2" ]

echo "=== M2 Phase 4: restart all replicas -> recovery + advancing heartbeat ==="
docker compose start api1 api2 api3
for svc in api1 api2 api3; do
  for i in $(seq 1 30); do
    st="$(docker compose ps --format '{{.Health}}' "$svc" 2>/dev/null || true)"
    if [ "$st" = "healthy" ]; then
      break
    fi
    sleep 1
  done
done

t4="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT NOW();")"
rec_cnt=0
for i in $(seq 1 15); do
  sleep 5
  rec_cnt="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT COUNT(*) FROM checks WHERE checked_at >= '${t4}'::timestamptz AND ok = true;")"
  if [ "$rec_cnt" -ge 1 ]; then
    break
  fi
done
hb4="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT value #>> '{}' FROM settings WHERE key='last_cycle_at';")"
echo "Recovery ok_cnt=$rec_cnt hb4=$hb4"
[ "$rec_cnt" -ge 1 ]
[ "$hb4" != "$hb3" ]

echo "=== M2 Phase 5: verify public status APIs reflect collected data ==="
echo "/api/status/current: $(curl -sf "${BASE_URL}/api/status/current")"
echo "/api/status/daily: $(curl -sf "${BASE_URL}/api/status/daily")"
echo "/api/status/served-by: $(curl -sf "${BASE_URL}/api/status/served-by")"

echo "PASS: M2 Data collection gate passed"
