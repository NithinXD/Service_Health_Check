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

docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "DELETE FROM checks;" >/dev/null

echo "--- Case 1: no checks yet ---"
empty_resp="$(curl -sf http://localhost:3001/api/status/current)"
echo "$empty_resp"
node -e '
const data = JSON.parse(process.argv[1]);
if (!("poller_last_cycle" in data)) throw new Error("missing poller_last_cycle");
if (!Array.isArray(data.targets) || data.targets.length !== 1) throw new Error("expected 1 target");
const t = data.targets[0];
if (t.id !== 1 || t.name !== "service" || t.ok !== null || t.checked_at !== null || t.latency_ms !== null || t.served_by !== null) {
  throw new Error("unexpected empty target payload: " + JSON.stringify(t));
}
' "$empty_resp"

echo "--- Case 2: older failed row, newer ok row ---"
docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "
INSERT INTO checks (target_id, checked_at, ok, http_status, latency_ms, error, served_by) VALUES
  (1, NOW() - interval '2 minutes', false, 503, 120, NULL, 'server1'),
  (1, NOW() - interval '1 minute', true, 200, 42, NULL, 'server2');
" >/dev/null

filled_resp="$(curl -sf http://localhost:3001/api/status/current)"
echo "$filled_resp"
node -e '
const data = JSON.parse(process.argv[1]);
const t = data.targets[0];
if (t.ok !== true || t.latency_ms !== 42 || t.served_by !== "server2" || !t.checked_at) {
  throw new Error("expected newer row with ok=true, served_by=server2, got: " + JSON.stringify(t));
}
' "$filled_resp"

echo "PASS: T1.2 /api/status/current matches contract"
