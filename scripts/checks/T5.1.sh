#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/../.."
set -a
[ -f .env ] && . ./.env
set +a

NGINX_PORT="${NGINX_PORT:-8081}"
BASE_URL="http://localhost:${NGINX_PORT}"

docker compose up -d --build db api1 api2 api3 nginx

for i in $(seq 1 30); do
  code="$(curl -s -o /dev/null -w '%{http_code}' "${BASE_URL}/health" || true)"
  if [ "$code" = "200" ]; then
    break
  fi
  sleep 1
done

echo "--- Case 1: no token -> 401 ---"
no_tok_code="$(curl -s -o /dev/null -w '%{http_code}' "${BASE_URL}/api/admin/settings")"
echo "no token HTTP $no_tok_code"
[ "$no_tok_code" = "401" ]

echo "--- Case 2: wrong password -> 401 ---"
bad_pw_code="$(curl -s -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' -d '{"password":"wrong-password"}' "${BASE_URL}/api/admin/login")"
echo "wrong password HTTP $bad_pw_code"
[ "$bad_pw_code" = "401" ]

echo "--- Case 3: valid login + 12 guarded calls through nginx (across all 3 replicas) ---"
login_resp="$(curl -sf -X POST -H 'Content-Type: application/json' -d "{\"password\":\"${ADMIN_PASSWORD}\"}" "${BASE_URL}/api/admin/login")"
token="$(node -e 'const d = JSON.parse(process.argv[1]); if (!d.token) throw new Error("missing token"); console.log(d.token);' "$login_resp")"

for i in $(seq 1 12); do
  code="$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer ${token}" "${BASE_URL}/api/admin/settings")"
  if [ "$code" != "200" ]; then
    echo "FAIL: guarded call $i returned HTTP $code" >&2
    exit 1
  fi
done
echo "12/12 guarded calls returned HTTP 200 across replicas"

echo "--- Case 4: invalid bearer token -> 401 ---"
bad_tok_code="$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer invalid.token.value" "${BASE_URL}/api/admin/settings")"
echo "invalid token HTTP $bad_tok_code"
[ "$bad_tok_code" = "401" ]

echo "PASS: T5.1 admin login and JWT guard verified across all replicas"
