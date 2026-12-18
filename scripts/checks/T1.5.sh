#!/usr/bin/env bash
set -euo pipefail
export MSYS_NO_PATHCONV=1

cd "$(dirname "$0")/../.."
set -a
[ -f .env ] && . ./.env
set +a

docker compose up -d --build db api1 api2 api3

for i in $(seq 1 30); do
  status="$(docker compose ps --format '{{.Health}}' db 2>/dev/null || true)"
  if [ "$status" = "healthy" ]; then
    break
  fi
  sleep 1
done

net="$(docker inspect -f '{{range $k,$v := .NetworkSettings.Networks}}{{$k}}{{end}}' "$(docker compose ps -q api1)")"

for pair in "api1:server1" "api2:server2" "api3:server3"; do
  host="${pair%%:*}"
  expected="${pair##*:}"
  out=""
  for i in $(seq 1 20); do
    if out="$(docker run --rm --network "$net" node:20-alpine wget -qO- "http://${host}:3000/health" 2>/dev/null)"; then
      break
    fi
    sleep 1
  done
  echo "$host -> $out"
  if [ "$out" != "{\"status\":\"ok\",\"server\":\"${expected}\"}" ]; then
    echo "FAIL: expected server '$expected' from $host, got '$out'" >&2
    exit 1
  fi
done

echo "PASS: T1.5 all three replicas answer with their own server name"
