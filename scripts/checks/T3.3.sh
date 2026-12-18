#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/../.."
set -a
[ -f .env ] && . ./.env
set +a

cleanup() {
  docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "UPDATE settings SET value='60' WHERE key='interval_seconds';" >/dev/null 2>&1 || true
}
trap cleanup EXIT

docker compose up -d --build db api1 api2 api3 nginx poller

# Wait until initial cycle writes last_cycle_at
for i in $(seq 1 30); do
  hb1="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT value #>> '{}' FROM settings WHERE key='last_cycle_at';")"
  if [ -n "$hb1" ]; then
    break
  fi
  sleep 1
done
echo "Initial last_cycle_at: $hb1"
[ -n "$hb1" ]

# Also confirm /api/status/current exposes poller_last_cycle
NGINX_PORT="${NGINX_PORT:-8081}"
cur_json="$(curl -sf "http://localhost:${NGINX_PORT}/api/status/current")"
echo "GET /api/status/current: $cur_json"
node -e '
const d = JSON.parse(process.argv[1]);
if (!d.poller_last_cycle) throw new Error("expected poller_last_cycle to be populated");
' "$cur_json"

# Capture poller container ID to prove no restart occurs
poller_cid_before="$(docker compose ps -q poller)"

echo "Setting interval_seconds=15 without restarting poller..."
docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "UPDATE settings SET value='15' WHERE key='interval_seconds';" >/dev/null

# Wait up to 65s for the first cycle after the existing 60s sleep finishes
t_start="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT NOW();")"
for i in $(seq 1 35); do
  cnt="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT COUNT(*) FROM checks WHERE checked_at >= '${t_start}'::timestamptz;")"
  if [ "$cnt" -ge 1 ]; then
    break
  fi
  sleep 2
done

# Now measure 3 more cycles (~48s at 15s interval) without restarting poller
t_fast="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT NOW();")"
echo "Waiting 50s to observe ~15s cadence..."
sleep 50

rows="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT checked_at, ok, served_by FROM checks WHERE checked_at >= '${t_fast}'::timestamptz ORDER BY checked_at;")"
echo "$rows"
fast_cnt="$(printf '%s\n' "$rows" | grep -c . || true)"
echo "Rows in 50s window: $fast_cnt"
if [ "$fast_cnt" -lt 3 ]; then
  echo "FAIL: expected at least 3 rows in 50s at 15s interval, got $fast_cnt" >&2
  exit 1
fi

hb2="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT value #>> '{}' FROM settings WHERE key='last_cycle_at';")"
echo "Updated last_cycle_at: $hb2"
if [ "$hb2" = "$hb1" ] || [[ "$hb2" < "$hb1" ]]; then
  echo "FAIL: last_cycle_at did not advance ($hb1 -> $hb2)" >&2
  exit 1
fi

poller_cid_after="$(docker compose ps -q poller)"
if [ "$poller_cid_before" != "$poller_cid_after" ]; then
  echo "FAIL: poller container changed ($poller_cid_before -> $poller_cid_after)" >&2
  exit 1
fi

docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "UPDATE settings SET value='60' WHERE key='interval_seconds';" >/dev/null
echo "PASS: T3.3 settings reload without restart and advancing heartbeat verified"
