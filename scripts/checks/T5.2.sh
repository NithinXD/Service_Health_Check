#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/../.."
set -a
[ -f .env ] && . ./.env
set +a

NGINX_PORT="${NGINX_PORT:-8081}"
BASE_URL="http://localhost:${NGINX_PORT}"

docker compose up -d --build db api1 api2 api3 nginx poller

for i in $(seq 1 30); do
  code="$(curl -s -o /dev/null -w '%{http_code}' "${BASE_URL}/health" || true)"
  if [ "$code" = "200" ]; then
    break
  fi
  sleep 1
done

login_resp="$(curl -sf -X POST -H 'Content-Type: application/json' -d "{\"password\":\"${ADMIN_PASSWORD}\"}" "${BASE_URL}/api/admin/login")"
TOKEN="$(node -e 'console.log(JSON.parse(process.argv[1]).token)' "$login_resp")"

cleanup() {
  curl -s -o /dev/null -X PUT -H "Authorization: Bearer ${TOKEN}" -H 'Content-Type: application/json' -d '{"interval_seconds":60}' "${BASE_URL}/api/admin/settings" || true
}
trap cleanup EXIT

echo "--- Case 1: GET /api/admin/settings ---"
get_resp="$(curl -sf -H "Authorization: Bearer ${TOKEN}" "${BASE_URL}/api/admin/settings")"
echo "$get_resp"
node -e '
const s = JSON.parse(process.argv[1]);
for (const k of ["interval_seconds", "timeout_ms", "retention_days", "failure_threshold"]) {
  if (!Number.isInteger(s[k]) || s[k] < 1) throw new Error("invalid setting " + k);
}
if ("last_cycle_at" in s) throw new Error("last_cycle_at should not be in editable settings");
' "$get_resp"

echo "--- Case 2: validation errors -> 400 ---"
c_zero="$(curl -s -o /dev/null -w '%{http_code}' -X PUT -H "Authorization: Bearer ${TOKEN}" -H 'Content-Type: application/json' -d '{"interval_seconds":0}' "${BASE_URL}/api/admin/settings")"
c_bogus="$(curl -s -o /dev/null -w '%{http_code}' -X PUT -H "Authorization: Bearer ${TOKEN}" -H 'Content-Type: application/json' -d '{"bogus":1}' "${BASE_URL}/api/admin/settings")"
c_float="$(curl -s -o /dev/null -w '%{http_code}' -X PUT -H "Authorization: Bearer ${TOKEN}" -H 'Content-Type: application/json' -d '{"interval_seconds":1.5}' "${BASE_URL}/api/admin/settings")"
echo "interval_seconds=0 -> $c_zero, bogus=1 -> $c_bogus, interval_seconds=1.5 -> $c_float"
[ "$c_zero" = "400" ]
[ "$c_bogus" = "400" ]
[ "$c_float" = "400" ]

echo "--- Case 3: PUT interval_seconds=30 and observe ~30s cadence with no poller restart ---"
poller_cid_before="$(docker compose ps -q poller)"
put_resp="$(curl -sf -X PUT -H "Authorization: Bearer ${TOKEN}" -H 'Content-Type: application/json' -d '{"interval_seconds":30}' "${BASE_URL}/api/admin/settings")"
echo "PUT response: $put_resp"

# Wait up to 65s for existing 60s sleep cycle to finish and pick up 30s interval
t_start="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT NOW();")"
for i in $(seq 1 35); do
  cnt="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT COUNT(*) FROM checks WHERE checked_at >= '${t_start}'::timestamptz;")"
  if [ "$cnt" -ge 1 ]; then
    break
  fi
  sleep 2
done

t_30="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT NOW();")"
echo "Waiting 65s to observe ~30s rows..."
sleep 65

rows="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT checked_at, ok, served_by FROM checks WHERE checked_at >= '${t_30}'::timestamptz ORDER BY checked_at;")"
echo "$rows"
cnt30="$(printf '%s\n' "$rows" | grep -c . || true)"
if [ "$cnt30" -lt 2 ]; then
  echo "FAIL: expected >=2 rows in 65s at 30s interval, got $cnt30" >&2
  exit 1
fi

poller_cid_after="$(docker compose ps -q poller)"
[ "$poller_cid_before" = "$poller_cid_after" ]

curl -sf -X PUT -H "Authorization: Bearer ${TOKEN}" -H 'Content-Type: application/json' -d '{"interval_seconds":60}' "${BASE_URL}/api/admin/settings" >/dev/null
echo "PASS: T5.2 admin settings validation and dynamic reload verified"
