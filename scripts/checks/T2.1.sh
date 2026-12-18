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

echo "--- GET / ---"
html_code="$(curl -s -o /dev/null -w '%{http_code}' "${BASE_URL}/")"
echo "GET / status: $html_code"
[ "$html_code" = "200" ]
curl -sf "${BASE_URL}/" | grep -q "Uptime Monitor"

echo "--- GET /api/status/current ---"
current="$(curl -sf "${BASE_URL}/api/status/current")"
echo "$current"
node -e '
const d = JSON.parse(process.argv[1]);
if (!Array.isArray(d.targets) || d.targets.length < 1) throw new Error("expected targets array");
' "$current"

echo "--- GET /health ---"
health="$(curl -si "${BASE_URL}/health" | tr -d '\r')"
echo "$health"
echo "$health" | grep -q "HTTP/1.1 200"
echo "$health" | grep -iq "^X-Served-By: server[123]$"

echo "PASS: T2.1 nginx serves web/, /api/, and /health on port ${NGINX_PORT}"
