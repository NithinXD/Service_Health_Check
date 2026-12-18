#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/../.."

echo "--- Step 1: Verify .env is git-ignored and .env.example exists ---"
git check-ignore -q .env
if git ls-files --error-unmatch .env >/dev/null 2>&1; then
  echo "FAIL: .env is tracked in git!" >&2
  exit 1
fi
[ -f .env.example ]
grep -q "JWT_SECRET=" .env.example
grep -q "ADMIN_PASSWORD=" .env.example
grep -q "POSTGRES_PASSWORD=" .env.example

echo "--- Step 2: Verify README documents run, test, real infra, TLS note, and CONFIGURED_REPLICAS ---"
grep -q "docker compose up -d --build" README.md
grep -q "CONFIGURED_REPLICAS" README.md
grep -iq "plain HTTP" README.md
grep -q "TLS" README.md

echo "--- Step 3: Fresh clone + .env runs with one command ---"
tmp_dir="$(mktemp -d)"
cleanup() {
  if [ -d "${tmp_dir}/repo" ]; then
    (cd "${tmp_dir}/repo" && docker compose -p uptime_fresh_clone down -v >/dev/null 2>&1 || true)
  fi
  rm -rf "$tmp_dir"
}
trap cleanup EXIT

git clone --quiet . "${tmp_dir}/repo"
cp .env "${tmp_dir}/repo/.env"
sed -i 's/^NGINX_PORT=.*/NGINX_PORT=18081/' "${tmp_dir}/repo/.env"
if ! grep -q '^NGINX_PORT=' "${tmp_dir}/repo/.env"; then
  echo "NGINX_PORT=18081" >> "${tmp_dir}/repo/.env"
fi

(
  cd "${tmp_dir}/repo"
  docker compose -p uptime_fresh_clone up -d --build
  for i in $(seq 1 30); do
    code="$(curl -s -o /dev/null -w '%{http_code}' http://localhost:18081/health || true)"
    if [ "$code" = "200" ]; then
      break
    fi
    sleep 1
  done
  curl -sf http://localhost:18081/ | grep -q "Service Uptime Monitor"
  curl -sf http://localhost:18081/admin.html | grep -q "Uptime Monitor Admin"
  curl -sf http://localhost:18081/api/status/current | grep -q '"service"'
  docker compose -p uptime_fresh_clone down -v
)

echo "PASS: T6.3 .env.example, git-ignored .env, README, and fresh-clone startup verified"
