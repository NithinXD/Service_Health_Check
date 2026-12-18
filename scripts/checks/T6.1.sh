#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/../.."
set -a
[ -f .env ] && . ./.env
set +a

NGINX_PORT="${NGINX_PORT:-8081}"
BASE_URL="http://localhost:${NGINX_PORT}"

cleanup() {
  docker compose restart nginx >/dev/null 2>&1 || true
}
trap cleanup EXIT

docker compose up -d db api1 api2 api3 nginx
docker compose restart nginx

for i in $(seq 1 30); do
  code="$(curl -s -o /dev/null -w '%{http_code}' "${BASE_URL}/health" || true)"
  if [ "$code" = "200" ]; then
    break
  fi
  sleep 1
done

docker compose exec -T nginx nginx -t

codes=()
for i in $(seq 1 6); do
  code="$(curl -s -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' -d '{"password":"wrong"}' "${BASE_URL}/api/admin/login")"
  echo "Attempt $i -> HTTP $code"
  codes+=("$code")
done

for i in 0 1 2 3 4; do
  if [ "${codes[$i]}" != "401" ]; then
    echo "FAIL: expected first 5 attempts to reach API and return 401, got ${codes[$i]}" >&2
    exit 1
  fi
done

if [ "${codes[5]}" != "429" ]; then
  echo "FAIL: expected 6th rapid login attempt to return 429, got ${codes[5]}" >&2
  exit 1
fi

echo "PASS: T6.1 6 rapid wrong-password logins end in HTTP 429"
