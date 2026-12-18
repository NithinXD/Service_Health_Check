#!/usr/bin/env bash
set -euo pipefail
export MSYS_NO_PATHCONV=1

cd "$(dirname "$0")/../.."
set -a
[ -f .env ] && . ./.env
set +a

docker compose up -d --build db api1

for i in $(seq 1 30); do
  code="$(curl -s -o /dev/null -w '%{http_code}' http://localhost:3001/health || true)"
  if [ "$code" = "200" ]; then
    break
  fi
  sleep 1
done

cleanup() {
  docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "DELETE FROM checks;" >/dev/null 2>&1 || true
}
trap cleanup EXIT

docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "
DELETE FROM checks;
INSERT INTO checks (target_id, checked_at, ok, http_status, latency_ms, error, served_by) VALUES
  (1, NOW() - interval '10 minutes', true, 200, 10, NULL, 'server1'),
  (1, NOW() - interval '8 minutes', true, 200, 12, NULL, 'server1'),
  (1, NOW() - interval '6 minutes', true, 200, 11, NULL, 'server1'),
  (1, NOW() - interval '5 minutes', true, 200, 14, NULL, 'server2'),
  (1, NOW() - interval '4 minutes', false, NULL, 5000, 'TimeoutError', NULL),
  (1, NOW() - interval '3 minutes', false, 503, 18, NULL, 'server3'),
  (1, NOW() - interval '200 hours', true, 200, 9, NULL, 'server1');
" >/dev/null

resp="$(curl -sf 'http://localhost:3001/api/status/served-by')"
echo "GET /api/status/served-by: $resp"

resp_capped="$(curl -sf 'http://localhost:3001/api/status/served-by?hours=999')"
echo "GET /api/status/served-by?hours=999: $resp_capped"

node -e '
for (const payload of [process.argv[1], process.argv[2]]) {
  const rows = JSON.parse(payload);
  if (!Array.isArray(rows) || rows.length !== 2) {
    throw new Error("expected 2 entries, got: " + JSON.stringify(rows));
  }
  const byName = Object.fromEntries(rows.map((r) => [r.served_by, r]));
  if (!byName.server1 || byName.server1.checks !== 3 || !byName.server1.last_seen) {
    throw new Error("unexpected server1 row: " + JSON.stringify(byName.server1));
  }
  if (!byName.server2 || byName.server2.checks !== 1 || !byName.server2.last_seen) {
    throw new Error("unexpected server2 row: " + JSON.stringify(byName.server2));
  }
}
' "$resp" "$resp_capped"

echo "PASS: T1.4 /api/status/served-by matches DB and ignores failed/out-of-window rows"
