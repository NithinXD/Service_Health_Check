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
  (1, NOW() - interval '5 minutes', true, 200, 10, NULL, 'server1'),
  (1, NOW() - interval '4 minutes', false, 503, 15, NULL, 'server2'),
  (1, NOW() - interval '3 minutes', true, 200, 12, NULL, 'server3'),
  (1, NOW() - interval '2 minutes', false, NULL, 5000, 'TimeoutError', NULL),
  (1, NOW() - interval '1 minute', true, 200, 11, NULL, 'server1'),
  (1, NOW() - interval '360 days', true, 200, 20, NULL, 'server1'),
  (1, NOW() - interval '400 days', false, 503, 25, NULL, 'server1');
" >/dev/null

sql_today="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "
SELECT t.name || '|' || to_char((c.checked_at AT TIME ZONE 'UTC')::date, 'YYYY-MM-DD') || '|' ||
       COUNT(*) FILTER (WHERE NOT c.ok) || '|' || COUNT(*)
FROM checks c
JOIN targets t ON t.id = c.target_id
WHERE c.checked_at >= date_trunc('day', NOW() AT TIME ZONE 'UTC') AT TIME ZONE 'UTC'
GROUP BY t.name, (c.checked_at AT TIME ZONE 'UTC')::date;
")"
echo "SQL today aggregate: $sql_today"

daily_default="$(curl -sf 'http://localhost:3001/api/status/daily')"
echo "GET /api/status/daily: $daily_default"

daily_capped="$(curl -sf 'http://localhost:3001/api/status/daily?days=9999')"
echo "GET /api/status/daily?days=9999: $daily_capped"

node -e '
const sqlParts = process.argv[1].split("|");
const defRows = JSON.parse(process.argv[2]);
const capRows = JSON.parse(process.argv[3]);

if (!Array.isArray(defRows) || defRows.length !== 1) {
  throw new Error("expected 1 row for default 30d window, got: " + JSON.stringify(defRows));
}
const r = defRows[0];
if (r.name !== sqlParts[0] || r.day !== sqlParts[1] || r.failed !== Number(sqlParts[2]) || r.total !== Number(sqlParts[3])) {
  throw new Error("API output mismatch against SQL: " + JSON.stringify(r) + " vs " + process.argv[1]);
}
if (r.failed !== 2 || r.total !== 5) {
  throw new Error("expected failed=2, total=5, got: " + JSON.stringify(r));
}
if (!Array.isArray(capRows) || capRows.length !== 2) {
  throw new Error("expected 2 rows (today + 360d ago, excluding 400d ago) when days=9999 capped at 365, got: " + JSON.stringify(capRows));
}
' "$sql_today" "$daily_default" "$daily_capped"

echo "PASS: T1.3 /api/status/daily matches DB and caps days at 365"
