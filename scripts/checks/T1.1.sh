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

echo "--- Step 1: DB up ---"
resp1="$(curl -si http://localhost:3001/health | tr -d '\r')"
echo "$resp1"
echo "$resp1" | grep -q "HTTP/1.1 200"
echo "$resp1" | grep -iq "^X-Served-By: server1$"
echo "$resp1" | grep -q '{"status":"ok","server":"server1"}'

echo "--- Step 2: DB stopped ---"
docker compose stop db
resp2="$(curl -si http://localhost:3001/health | tr -d '\r')"
echo "$resp2"
echo "$resp2" | grep -q "HTTP/1.1 503"
echo "$resp2" | grep -iq "^X-Served-By: server1$"
echo "$resp2" | grep -q '{"status":"db_down","server":"server1"}'

echo "--- Step 3: DB restarted ---"
docker compose start db
for i in $(seq 1 30); do
  status="$(docker compose ps --format '{{.Health}}' db 2>/dev/null || true)"
  if [ "$status" = "healthy" ]; then
    break
  fi
  sleep 1
done

resp3="$(curl -si http://localhost:3001/health | tr -d '\r')"
echo "$resp3"
echo "$resp3" | grep -q "HTTP/1.1 200"
echo "$resp3" | grep -iq "^X-Served-By: server1$"
echo "$resp3" | grep -q '{"status":"ok","server":"server1"}'

echo "PASS: T1.1 /health reflects DB state and sets X-Served-By"
