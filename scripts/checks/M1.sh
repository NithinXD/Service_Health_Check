#!/usr/bin/env bash
set -euo pipefail
export MSYS_NO_PATHCONV=1

cd "$(dirname "$0")/../.."

echo "=== M1 Step 1: Clean down -v + T0.2 schema & seed check ==="
./scripts/checks/T0.2.sh

echo "=== M1 Step 2: T1.5 three replicas check ==="
./scripts/checks/T1.5.sh

echo "=== M1 Step 3: Stop api2, confirm api1 and api3 remain healthy ==="
docker compose stop api2
net="$(docker inspect -f '{{range $k,$v := .NetworkSettings.Networks}}{{$k}}{{end}}' "$(docker compose ps -q api1)")"

out1="$(docker run --rm --network "$net" node:20-alpine wget -qO- http://api1:3000/health)"
out3="$(docker run --rm --network "$net" node:20-alpine wget -qO- http://api3:3000/health)"
echo "api1 (with api2 stopped) -> $out1"
echo "api3 (with api2 stopped) -> $out3"
[ "$out1" = '{"status":"ok","server":"server1"}' ]
[ "$out3" = '{"status":"ok","server":"server3"}' ]

if docker run --rm --network "$net" node:20-alpine wget -qO- -T 2 http://api2:3000/health >/dev/null 2>&1; then
  echo "FAIL: api2 responded even though it was stopped" >&2
  exit 1
fi
echo "api2 confirmed stopped/unreachable"

echo "=== M1 Step 4: Verify status endpoints on api1 and api3 ==="
cur1="$(docker run --rm --network "$net" node:20-alpine wget -qO- http://api1:3000/api/status/current)"
daily3="$(docker run --rm --network "$net" node:20-alpine wget -qO- http://api3:3000/api/status/daily)"
sb3="$(docker run --rm --network "$net" node:20-alpine wget -qO- http://api3:3000/api/status/served-by)"
echo "api1 /api/status/current -> $cur1"
echo "api3 /api/status/daily -> $daily3"
echo "api3 /api/status/served-by -> $sb3"

echo "=== M1 Step 5: Restart api2 and verify all services ==="
docker compose start api2
for i in $(seq 1 20); do
  if out2="$(docker run --rm --network "$net" node:20-alpine wget -qO- http://api2:3000/health 2>/dev/null)"; then
    break
  fi
  sleep 1
done
echo "api2 (restarted) -> $out2"
[ "$out2" = '{"status":"ok","server":"server2"}' ]

docker compose ps
echo "PASS: M1 Foundation and replicas gate passed"
