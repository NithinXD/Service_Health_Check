#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/../.."
set -a
[ -f .env ] && . ./.env
set +a

docker compose up -d --build db api1 api2 api3 nginx poller
docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "DELETE FROM checks;" >/dev/null
docker compose restart poller

echo "Waiting 185s (~3 minutes) for poller cycles at default 60s interval..."
sleep 185

rows="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT checked_at, ok, latency_ms, served_by FROM checks ORDER BY checked_at;")"
echo "$rows"

count="$(printf '%s\n' "$rows" | grep -c . || true)"
echo "Total rows collected: $count"
if [ "$count" -lt 3 ]; then
  echo "FAIL: expected at least 3 rows in ~3 minutes, got $count" >&2
  exit 1
fi

bad_ok="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT COUNT(*) FROM checks WHERE ok IS NOT TRUE OR served_by IS NULL;")"
if [ "$bad_ok" != "0" ]; then
  echo "FAIL: found $bad_ok rows without ok=true and non-null served_by" >&2
  exit 1
fi

distinct_servers="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT COUNT(DISTINCT served_by) FROM checks;")"
echo "Distinct served_by count: $distinct_servers"
if [ "$distinct_servers" -lt 2 ]; then
  echo "WARN/INFO: only $distinct_servers distinct served_by seen in 3-4 cycles (nginx multi-worker); waiting up to 7 more cycles if needed..."
  for i in $(seq 1 7); do
    sleep 60
    distinct_servers="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT COUNT(DISTINCT served_by) FROM checks;")"
    echo "After extra cycle $i -> distinct served_by: $distinct_servers"
    if [ "$distinct_servers" -ge 2 ]; then
      break
    fi
  done
fi

if [ "$distinct_servers" -lt 2 ]; then
  echo "FAIL: expected >1 distinct served_by across cycles, got $distinct_servers" >&2
  exit 1
fi

echo "PASS: T3.1 poller records periodic ok=true checks with varied served_by"
