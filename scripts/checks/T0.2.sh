#!/usr/bin/env bash
set -euo pipefail
export MSYS_NO_PATHCONV=1

cd "$(dirname "$0")/../.."
set -a
[ -f .env ] && . ./.env
set +a

docker compose down -v
docker compose up -d db

for i in $(seq 1 30); do
  status="$(docker compose ps --format '{{.Health}}' db 2>/dev/null || true)"
  if [ "$status" = "healthy" ]; then
    break
  fi
  sleep 1
done

status="$(docker compose ps --format '{{.Health}}' db)"
if [ "$status" != "healthy" ]; then
  echo "FAIL: db health is '$status', expected 'healthy'" >&2
  exit 1
fi

targets_out="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT name, health_url FROM targets;")"
echo "targets: $targets_out"
if [ "$targets_out" != "service|http://nginx/health" ]; then
  echo "FAIL: unexpected targets rows: '$targets_out'" >&2
  exit 1
fi

settings_out="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT key FROM settings ORDER BY key;")"
echo "settings keys:"
echo "$settings_out"
expected_keys=$'failure_threshold\ninterval_seconds\nretention_days\ntimeout_ms'
if [ "$settings_out" != "$expected_keys" ]; then
  echo "FAIL: unexpected settings keys" >&2
  exit 1
fi

served_by_col="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT column_name FROM information_schema.columns WHERE table_name='checks' AND column_name='served_by';")"
if [ "$served_by_col" != "served_by" ]; then
  echo "FAIL: missing checks.served_by column" >&2
  exit 1
fi

echo "PASS: T0.2 schema and seed verified"
