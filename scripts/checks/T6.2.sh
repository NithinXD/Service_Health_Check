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
TEST_TARGET_ID=""

cleanup() {
  docker compose start poller >/dev/null 2>&1 || true
  if [ -n "$TEST_TARGET_ID" ]; then
    curl -s -o /dev/null -X DELETE -H "Authorization: Bearer ${TOKEN}" "${BASE_URL}/api/admin/targets/${TEST_TARGET_ID}" || true
  fi
  curl -s -o /dev/null -X PUT -H "Authorization: Bearer ${TOKEN}" -H 'Content-Type: application/json' -d '{"failure_threshold":1,"interval_seconds":60}' "${BASE_URL}/api/admin/settings" || true
}
trap cleanup EXIT

echo "--- Step 1: Set failure_threshold = 3 ---"
curl -sf -X PUT -H "Authorization: Bearer ${TOKEN}" -H 'Content-Type: application/json' -d '{"failure_threshold":3}' "${BASE_URL}/api/admin/settings" >/dev/null

echo "--- Step 2: Create test target starting ok=true, then flip URL to failing endpoint ---"
created="$(curl -sf -X POST -H "Authorization: Bearer ${TOKEN}" -H 'Content-Type: application/json' -d '{"name":"threshold-test","health_url":"http://nginx/health"}' "${BASE_URL}/api/admin/targets")"
TEST_TARGET_ID="$(node -e 'console.log(JSON.parse(process.argv[1]).id)' "$created")"

# Seed an initial ok=true check and verify sequential failure progression (1 -> ok:true, 2 -> ok:true, 3 -> ok:false)
docker compose stop poller >/dev/null
docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "
INSERT INTO checks (target_id, checked_at, ok, http_status, latency_ms, error, served_by)
VALUES (${TEST_TARGET_ID}, NOW() - interval '4 minutes', true, 200, 10, NULL, 'server1');
" >/dev/null

get_target_ok() {
  local resp
  resp="$(curl -sf "${BASE_URL}/api/status/current")"
  node -e '
  const d = JSON.parse(process.argv[1]);
  const t = d.targets.find((x) => x.id === Number(process.argv[2]));
  if (!t) throw new Error("target not found");
  console.log(String(t.ok));
  ' "$resp" "$TEST_TARGET_ID"
}

[ "$(get_target_ok)" = "true" ]

echo "--- 1st failed check -> still ok:true ---"
docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "
INSERT INTO checks (target_id, checked_at, ok, http_status, latency_ms, error, served_by)
VALUES (${TEST_TARGET_ID}, NOW() - interval '3 minutes', false, 502, 5, NULL, NULL);
" >/dev/null
ok1="$(get_target_ok)"
echo "after 1 failure: ok=$ok1"
[ "$ok1" = "true" ]

echo "--- 2nd failed check -> still ok:true ---"
docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "
INSERT INTO checks (target_id, checked_at, ok, http_status, latency_ms, error, served_by)
VALUES (${TEST_TARGET_ID}, NOW() - interval '2 minutes', false, 502, 5, NULL, NULL);
" >/dev/null
ok2="$(get_target_ok)"
echo "after 2 failures: ok=$ok2"
[ "$ok2" = "true" ]

echo "--- 3rd consecutive failed check -> flips to ok:false ---"
docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "
INSERT INTO checks (target_id, checked_at, ok, http_status, latency_ms, error, served_by)
VALUES (${TEST_TARGET_ID}, NOW() - interval '1 minute', false, 502, 5, NULL, NULL);
" >/dev/null
ok3="$(get_target_ok)"
echo "after 3 failures: ok=$ok3"
[ "$ok3" = "false" ]

# Confirm raw rows in checks table remain unchanged (1 ok=true, 3 ok=false)
raw_counts="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT COUNT(*) FILTER (WHERE ok), COUNT(*) FILTER (WHERE NOT ok) FROM checks WHERE target_id = ${TEST_TARGET_ID};")"
echo "raw check counts (ok|failed): $raw_counts"
[ "$raw_counts" = "1|3" ]

echo "--- Recovery check: 1 ok=true check -> immediately flips back to ok:true ---"
docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "
INSERT INTO checks (target_id, checked_at, ok, http_status, latency_ms, error, served_by)
VALUES (${TEST_TARGET_ID}, NOW(), true, 200, 8, NULL, 'server2');
" >/dev/null
ok4="$(get_target_ok)"
echo "after recovery check: ok=$ok4"
[ "$ok4" = "true" ]

curl -sf -X DELETE -H "Authorization: Bearer ${TOKEN}" "${BASE_URL}/api/admin/targets/${TEST_TARGET_ID}" >/dev/null
TEST_TARGET_ID=""
curl -sf -X PUT -H "Authorization: Bearer ${TOKEN}" -H 'Content-Type: application/json' -d '{"failure_threshold":1}' "${BASE_URL}/api/admin/settings" >/dev/null
docker compose start poller >/dev/null

echo "PASS: T6.2 failure_threshold honored in /api/status/current while raw rows remain unchanged"
