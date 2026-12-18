#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/../.."
set -a
[ -f .env ] && . ./.env
set +a

docker compose up -d --build db api1 api2 api3 nginx poller

# Insert a 200-day-old check row and a recent (1-day-old) check row
docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "
INSERT INTO checks (target_id, checked_at, ok, http_status, latency_ms, error, served_by) VALUES
  (1, NOW() - interval '200 days', true, 200, 10, NULL, 'server1'),
  (1, NOW() - interval '1 day', true, 200, 12, NULL, 'server2');
" >/dev/null

old_before="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT COUNT(*) FROM checks WHERE checked_at < NOW() - interval '190 days';")"
echo "Old rows before restart: $old_before"
[ "$old_before" -ge 1 ]

echo "Restarting poller to trigger startup retention cleanup..."
docker compose restart poller

for i in $(seq 1 30); do
  old_after="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT COUNT(*) FROM checks WHERE checked_at < NOW() - interval '190 days';")"
  if [ "$old_after" = "0" ]; then
    break
  fi
  sleep 1
done

old_after="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT COUNT(*) FROM checks WHERE checked_at < NOW() - interval '190 days';")"
recent_after="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT COUNT(*) FROM checks WHERE checked_at >= NOW() - interval '2 days';")"
echo "Old rows after restart: $old_after"
echo "Recent rows remaining: $recent_after"

if [ "$old_after" != "0" ]; then
  echo "FAIL: 200-day-old row was not deleted on poller startup" >&2
  exit 1
fi
if [ "$recent_after" -lt 1 ]; then
  echo "FAIL: recent rows were unexpectedly deleted" >&2
  exit 1
fi

echo "PASS: T3.4 retention cleanup deletes >retention_days rows on startup while keeping recent rows"
