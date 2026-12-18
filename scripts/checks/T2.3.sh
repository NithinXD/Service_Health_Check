#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/../.."
set -a
[ -f .env ] && . ./.env
set +a

NGINX_PORT="${NGINX_PORT:-8081}"
BASE_URL="http://localhost:${NGINX_PORT}"

cleanup() {
  docker compose start api1 api2 api3 >/dev/null 2>&1 || true
}
trap cleanup EXIT

docker compose up -d db api1 api2 api3 nginx

for i in $(seq 1 30); do
  code="$(curl -s -o /dev/null -w '%{http_code}' "${BASE_URL}/health" || true)"
  if [ "$code" = "200" ]; then
    break
  fi
  sleep 1
done

echo "--- Step 1: stop api1, 30 requests -> all 200, none server1 ---"
docker compose stop api1
for i in $(seq 1 30); do
  resp="$(curl -si "${BASE_URL}/health" | tr -d '\r')"
  code="$(printf '%s\n' "$resp" | awk 'NR==1{print $2}')"
  srv="$(printf '%s\n' "$resp" | grep -i '^x-served-by:' | awk '{print $2}')"
  if [ "$code" != "200" ] || [ "$srv" = "server1" ] || [ -z "$srv" ]; then
    echo "FAIL (step 1, req $i): code=$code served_by=$srv" >&2
    exit 1
  fi
done
echo "30/30 returned 200 without server1"

echo "--- Step 2: also stop api2, 30 requests -> all 200 from server3 ---"
docker compose stop api2
for i in $(seq 1 30); do
  resp="$(curl -si "${BASE_URL}/health" | tr -d '\r')"
  code="$(printf '%s\n' "$resp" | awk 'NR==1{print $2}')"
  srv="$(printf '%s\n' "$resp" | grep -i '^x-served-by:' | awk '{print $2}')"
  if [ "$code" != "200" ] || [ "$srv" != "server3" ]; then
    echo "FAIL (step 2, req $i): code=$code served_by=$srv" >&2
    exit 1
  fi
done
echo "30/30 returned 200 from server3"

echo "--- Step 3: stop api3 as well -> 502 or 503 ---"
docker compose stop api3
for i in $(seq 1 5); do
  code="$(curl -s -o /dev/null -w '%{http_code}' "${BASE_URL}/health")"
  echo "full outage req $i -> HTTP $code"
  if [ "$code" != "502" ] && [ "$code" != "503" ]; then
    echo "FAIL (step 3): expected 502 or 503, got $code" >&2
    exit 1
  fi
done

echo "--- Step 4: restart all replicas -> all three serve again ---"
docker compose start api1 api2 api3
for svc in api1 api2 api3; do
  for i in $(seq 1 30); do
    st="$(docker compose ps --format '{{.Health}}' "$svc" 2>/dev/null || true)"
    if [ "$st" = "healthy" ]; then
      break
    fi
    sleep 1
  done
done

# Allow nginx fail_timeout (5s) to elapse before sampling all three upstreams
sleep 6

seen=""
for i in $(seq 1 12); do
  resp="$(curl -si "${BASE_URL}/health" | tr -d '\r')"
  code="$(printf '%s\n' "$resp" | awk 'NR==1{print $2}')"
  srv="$(printf '%s\n' "$resp" | grep -i '^x-served-by:' | awk '{print $2}')"
  if [ "$code" != "200" ]; then
    echo "FAIL (step 4, req $i): expected 200, got $code" >&2
    exit 1
  fi
  seen="${seen}${srv}"$'\n'
done

for srv in server1 server2 server3; do
  c="$(printf '%s' "$seen" | grep -cx "$srv" || true)"
  echo "recovered $srv count: $c"
  if [ "$c" -lt 1 ]; then
    echo "FAIL (step 4): $srv did not serve after recovery" >&2
    exit 1
  fi
done

echo "PASS: T2.3 failover and recovery verified through nginx"
