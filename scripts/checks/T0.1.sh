#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/../.."

# Verify expected Section 4 skeleton directories/files exist
for path in docker-compose.yml nginx.conf db/init.sql api poller web scripts/checks README.md; do
  if [ ! -e "$path" ]; then
    echo "FAIL: missing $path" >&2
    exit 1
  fi
done

docker compose up -d db

for i in $(seq 1 30); do
  status="$(docker compose ps --format '{{.Health}}' db 2>/dev/null || true)"
  if [ "$status" = "healthy" ]; then
    break
  fi
  sleep 1
done

docker compose ps db
status="$(docker compose ps --format '{{.Health}}' db)"
if [ "$status" != "healthy" ]; then
  echo "FAIL: db health is '$status', expected 'healthy'" >&2
  exit 1
fi

echo "PASS: T0.1 db is healthy"
