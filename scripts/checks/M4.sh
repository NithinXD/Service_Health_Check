#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/../.."
set -a
[ -f .env ] && . ./.env
set +a

NGINX_PORT="${NGINX_PORT:-8081}"
BASE_URL="http://localhost:${NGINX_PORT}"

cleanup() {
  docker compose start db api1 api2 api3 poller >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "=== M4 Step 1: Clean down -v + T0.2 schema & seed ==="
./scripts/checks/T0.2.sh

echo "=== M4 Step 2: Build and start full stack ==="
docker compose up --build -d

for i in $(seq 1 30); do
  code="$(curl -s -o /dev/null -w '%{http_code}' "${BASE_URL}/health" || true)"
  if [ "$code" = "200" ]; then
    break
  fi
  sleep 1
done

echo "=== M4 Step 3: T1.1-T1.4 regression via nginx (3001 removed in T1.5) ==="
# Stop poller temporarily so T1.2-T1.4 manual SQL fixtures stay deterministic
docker compose stop poller

# T1.1 DB-backed /health (200 -> stop db -> 503 -> start db -> 200)
h_up="$(curl -si "${BASE_URL}/health" | tr -d '\r')"
echo "$h_up" | grep -q "HTTP/1.1 200"
echo "$h_up" | grep -iq "^X-Served-By: server[123]$"
docker compose stop db
h_down="$(curl -si "${BASE_URL}/health" | tr -d '\r')"
echo "$h_down" | grep -q "HTTP/1.1 503"
echo "$h_down" | grep -iq "^X-Served-By: server[123]$"
echo "$h_down" | grep -q '"status":"db_down"'
docker compose start db
for i in $(seq 1 30); do
  st="$(docker compose ps --format '{{.Health}}' db 2>/dev/null || true)"
  if [ "$st" = "healthy" ]; then break; fi
  sleep 1
done
curl -si "${BASE_URL}/health" | tr -d '\r' | grep -q "HTTP/1.1 200"

# T1.2 /api/status/current
docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "DELETE FROM checks;" >/dev/null
cur_empty="$(curl -sf "${BASE_URL}/api/status/current")"
node -e 'const t = JSON.parse(process.argv[1]).targets[0]; if (t.ok !== null) throw new Error("expected ok:null");' "$cur_empty"
docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "
INSERT INTO checks (target_id, checked_at, ok, http_status, latency_ms, error, served_by) VALUES
  (1, NOW() - interval '2 minutes', false, 503, 120, NULL, 'server1'),
  (1, NOW() - interval '1 minute', true, 200, 42, NULL, 'server2');
" >/dev/null
cur_filled="$(curl -sf "${BASE_URL}/api/status/current")"
node -e 'const t = JSON.parse(process.argv[1]).targets[0]; if (t.ok !== true || t.served_by !== "server2") throw new Error("expected newer row");' "$cur_filled"

# T1.3 /api/status/daily
docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "
DELETE FROM checks;
INSERT INTO checks (target_id, checked_at, ok, http_status, latency_ms, error, served_by) VALUES
  (1, NOW() - interval '5 minutes', true, 200, 10, NULL, 'server1'),
  (1, NOW() - interval '4 minutes', false, 503, 15, NULL, 'server2'),
  (1, NOW() - interval '3 minutes', true, 200, 12, NULL, 'server3'),
  (1, NOW() - interval '2 minutes', false, NULL, 5000, 'TimeoutError', NULL),
  (1, NOW() - interval '1 minute', true, 200, 11, NULL, 'server1'),
  (1, NOW() - interval '400 days', false, 503, 25, NULL, 'server1');
" >/dev/null
daily_res="$(curl -sf "${BASE_URL}/api/status/daily?days=9999")"
node -e 'const r = JSON.parse(process.argv[1]); if (r.length !== 1 || r[0].failed !== 2 || r[0].total !== 5) throw new Error("daily mismatch: " + process.argv[1]);' "$daily_res"

# T1.4 /api/status/served-by
docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "
DELETE FROM checks;
INSERT INTO checks (target_id, checked_at, ok, http_status, latency_ms, error, served_by) VALUES
  (1, NOW() - interval '10 minutes', true, 200, 10, NULL, 'server1'),
  (1, NOW() - interval '8 minutes', true, 200, 12, NULL, 'server1'),
  (1, NOW() - interval '6 minutes', true, 200, 11, NULL, 'server1'),
  (1, NOW() - interval '5 minutes', true, 200, 14, NULL, 'server2'),
  (1, NOW() - interval '4 minutes', false, NULL, 5000, 'TimeoutError', NULL);
" >/dev/null
sb_res="$(curl -sf "${BASE_URL}/api/status/served-by")"
node -e '
const m = Object.fromEntries(JSON.parse(process.argv[1]).map((r) => [r.served_by, r]));
if (Object.keys(m).length !== 2 || m.server1.checks !== 3 || m.server2.checks !== 1) throw new Error("served-by mismatch: " + process.argv[1]);
' "$sb_res"
docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "DELETE FROM checks;" >/dev/null
docker compose start poller

echo "=== M4 Step 4: T1.5 & Epic 2 (T2.1 - T2.3) ==="
./scripts/checks/T1.5.sh
./scripts/checks/T2.1.sh
./scripts/checks/T2.2.sh
./scripts/checks/T2.3.sh

echo "=== M4 Step 5: Epic 3 (T3.1 - T3.4) ==="
./scripts/checks/T3.1.sh
./scripts/checks/T3.2.sh
./scripts/checks/T3.3.sh
./scripts/checks/T3.4.sh

echo "=== M4 Step 6: Epic 4 (T4.1 - T4.3) ==="
./scripts/checks/T4.1.sh
./scripts/checks/T4.2.sh
./scripts/checks/T4.3.sh

echo "=== M4 Step 7: Epic 5 (T5.1 - T5.4) ==="
./scripts/checks/T5.1.sh
./scripts/checks/T5.2.sh
./scripts/checks/T5.3.sh
./scripts/checks/T5.4.sh

echo "PASS: M4 Full feature-complete regression passed"
