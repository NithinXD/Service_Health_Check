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
CREATED_ID=""

cleanup() {
  if [ -n "$CREATED_ID" ]; then
    curl -s -o /dev/null -X DELETE -H "Authorization: Bearer ${TOKEN}" "${BASE_URL}/api/admin/targets/${CREATED_ID}" || true
  fi
  curl -s -o /dev/null -X PUT -H "Authorization: Bearer ${TOKEN}" -H 'Content-Type: application/json' -d '{"interval_seconds":60}' "${BASE_URL}/api/admin/settings" || true
}
trap cleanup EXIT

echo "--- Case 1: auth & URL validation ---"
unauth_code="$(curl -s -o /dev/null -w '%{http_code}' "${BASE_URL}/api/admin/targets")"
[ "$unauth_code" = "401" ]

bad_url_code="$(curl -s -o /dev/null -w '%{http_code}' -X POST -H "Authorization: Bearer ${TOKEN}" -H 'Content-Type: application/json' -d '{"name":"bad","health_url":"ftp://example.com/health"}' "${BASE_URL}/api/admin/targets")"
echo "ftp:// health_url -> HTTP $bad_url_code"
[ "$bad_url_code" = "400" ]

echo "--- Case 2: create second target http://nginx/health -> rows appear within one interval ---"
curl -sf -X PUT -H "Authorization: Bearer ${TOKEN}" -H 'Content-Type: application/json' -d '{"interval_seconds":15}' "${BASE_URL}/api/admin/settings" >/dev/null
create_resp="$(curl -sf -X POST -H "Authorization: Bearer ${TOKEN}" -H 'Content-Type: application/json' -d '{"name":"secondary","health_url":"http://nginx/health"}' "${BASE_URL}/api/admin/targets")"
echo "Created: $create_resp"
CREATED_ID="$(node -e 'const d = JSON.parse(process.argv[1]); if (!d.id || d.enabled !== true) throw new Error("bad create resp"); console.log(d.id);' "$create_resp")"

rows_cnt=0
for i in $(seq 1 35); do
  rows_cnt="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT COUNT(*) FROM checks WHERE target_id = ${CREATED_ID};")"
  if [ "$rows_cnt" -ge 1 ]; then
    break
  fi
  sleep 2
done
echo "Checks recorded for target ${CREATED_ID}: $rows_cnt"
[ "$rows_cnt" -ge 1 ]

echo "--- Case 3: disable target (enabled=false) -> rows stop ---"
upd_resp="$(curl -sf -X PUT -H "Authorization: Bearer ${TOKEN}" -H 'Content-Type: application/json' -d '{"enabled":false}' "${BASE_URL}/api/admin/targets/${CREATED_ID}")"
echo "Updated: $upd_resp"
node -e 'if (JSON.parse(process.argv[1]).enabled !== false) throw new Error("expected enabled=false");' "$upd_resp"

# Wait for 2 cycles of target 1 (service) to prove target 2 stops receiving rows
t_mark="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT NOW();")"
for i in $(seq 1 25); do
  t1_cnt="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT COUNT(*) FROM checks WHERE target_id = 1 AND checked_at >= '${t_mark}'::timestamptz;")"
  if [ "$t1_cnt" -ge 2 ]; then
    break
  fi
  sleep 2
done
t2_after="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT COUNT(*) FROM checks WHERE target_id = ${CREATED_ID} AND checked_at >= '${t_mark}'::timestamptz;")"
echo "Target 2 new rows after disable (while target 1 had $t1_cnt cycles): $t2_after"
[ "$t2_after" = "0" ]

echo "--- Case 4: delete target -> disappears from /api/status/current ---"
del_resp="$(curl -sf -X DELETE -H "Authorization: Bearer ${TOKEN}" "${BASE_URL}/api/admin/targets/${CREATED_ID}")"
echo "Deleted: $del_resp"
CREATED_ID=""

cur_resp="$(curl -sf "${BASE_URL}/api/status/current")"
echo "GET /api/status/current: $cur_resp"
node -e '
const d = JSON.parse(process.argv[1]);
if (d.targets.some((t) => t.name === "secondary")) throw new Error("deleted target still in /api/status/current");
' "$cur_resp"

curl -sf -X PUT -H "Authorization: Bearer ${TOKEN}" -H 'Content-Type: application/json' -d '{"interval_seconds":60}' "${BASE_URL}/api/admin/settings" >/dev/null
echo "PASS: T5.3 targets CRUD endpoints and poller lifecycle verified"
