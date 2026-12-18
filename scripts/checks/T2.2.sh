#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/../.."
set -a
[ -f .env ] && . ./.env
set +a

NGINX_PORT="${NGINX_PORT:-8081}"
BASE_URL="http://localhost:${NGINX_PORT}"

docker compose up -d db api1 api2 api3 nginx

for i in $(seq 1 30); do
  code="$(curl -s -o /dev/null -w '%{http_code}' "${BASE_URL}/health" || true)"
  if [ "$code" = "200" ]; then
    break
  fi
  sleep 1
done

counts_raw=""
for i in $(seq 1 12); do
  hdr="$(curl -si "${BASE_URL}/health" | tr -d '\r' | grep -i '^x-served-by:' | awk '{print $2}')"
  echo "call $i -> $hdr"
  counts_raw="${counts_raw}${hdr}"$'\n'
done

for srv in server1 server2 server3; do
  c="$(printf '%s' "$counts_raw" | grep -cx "$srv" || true)"
  echo "$srv count: $c"
  if [ "$c" -lt 3 ] || [ "$c" -gt 5 ]; then
    echo "FAIL: expected $srv around 4 times out of 12, got $c" >&2
    exit 1
  fi
done

echo "PASS: T2.2 round-robin spreads 12 calls across server1, server2, server3"
