#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/../.."
set -a
[ -f .env ] && . ./.env
set +a

cleanup() {
  docker compose start api1 api2 api3 >/dev/null 2>&1 || true
}
trap cleanup EXIT

docker compose up -d --build db api1 api2 api3 nginx poller

echo "--- Part A: unit verify checkOne error paths (502/503, ECONNREFUSED, TimeoutError) ---"
docker compose exec -T poller node --input-type=module -e '
import http from "node:http";
import { checkOne } from "./poller.js";

const srv = http.createServer((req, res) => {
  if (req.url === "/502") {
    res.writeHead(502);
    res.end();
  } else if (req.url === "/503") {
    res.writeHead(503, { "X-Served-By": "server1" });
    res.end();
  } else if (req.url === "/slow") {
    setTimeout(() => { res.writeHead(200); res.end(); }, 500);
  } else {
    res.writeHead(200, { "X-Served-By": "server1" });
    res.end();
  }
});

await new Promise((r) => srv.listen(0, "127.0.0.1", r));
const port = srv.address().port;

const r502 = await checkOne({ id: 1, health_url: `http://127.0.0.1:${port}/502` }, 1000);
if (r502.ok !== false || r502.httpStatus !== 502 || r502.servedBy !== null) {
  throw new Error("unexpected 502 result: " + JSON.stringify(r502));
}

const r503 = await checkOne({ id: 1, health_url: `http://127.0.0.1:${port}/503` }, 1000);
if (r503.ok !== false || r503.httpStatus !== 503 || r503.servedBy !== "server1") {
  throw new Error("unexpected 503 result: " + JSON.stringify(r503));
}

const rTimeout = await checkOne({ id: 1, health_url: `http://127.0.0.1:${port}/slow` }, 100);
if (rTimeout.ok !== false || rTimeout.httpStatus !== null || rTimeout.error !== "TimeoutError" || rTimeout.servedBy !== null) {
  throw new Error("unexpected timeout result: " + JSON.stringify(rTimeout));
}

srv.closeAllConnections();
await new Promise((r) => srv.close(r));
const closedSrv = http.createServer();
await new Promise((r) => closedSrv.listen(0, "127.0.0.1", r));
const closedPort = closedSrv.address().port;
await new Promise((r) => closedSrv.close(r));
const rRefused = await checkOne({ id: 1, health_url: `http://127.0.0.1:${closedPort}/health` }, 1000);
if (rRefused.ok !== false || rRefused.httpStatus !== null || rRefused.error !== "ECONNREFUSED" || rRefused.servedBy !== null) {
  throw new Error("unexpected ECONNREFUSED result: " + JSON.stringify(rRefused));
}
console.log("Unit error paths verified:", JSON.stringify({ r502, r503, rTimeout, rRefused }));
'

echo "--- Part B: stop api2, wait 3 minutes -> all new rows ok=true, none server2 ---"
docker compose stop api2
t_degraded="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT NOW();")"
sleep 185

degraded_rows="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT checked_at, ok, http_status, served_by FROM checks WHERE checked_at >= '${t_degraded}'::timestamptz ORDER BY checked_at;")"
echo "$degraded_rows"
degraded_cnt="$(printf '%s\n' "$degraded_rows" | grep -c . || true)"
if [ "$degraded_cnt" -lt 2 ]; then
  echo "FAIL: expected >= 2 rows during degraded window, got $degraded_cnt" >&2
  exit 1
fi
bad_degraded="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT COUNT(*) FROM checks WHERE checked_at >= '${t_degraded}'::timestamptz AND (ok IS NOT TRUE OR served_by = 'server2' OR served_by IS NULL);")"
if [ "$bad_degraded" != "0" ]; then
  echo "FAIL: degraded window had $bad_degraded unexpected rows" >&2
  exit 1
fi

echo "--- Part C: stop all three replicas, wait 2 minutes -> ok=false with 502/503 or error ---"
docker compose stop api1 api3
t_outage="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT NOW();")"
sleep 125

outage_rows="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT checked_at, ok, http_status, error, served_by FROM checks WHERE checked_at >= '${t_outage}'::timestamptz ORDER BY checked_at;")"
echo "$outage_rows"
outage_cnt="$(printf '%s\n' "$outage_rows" | grep -c . || true)"
if [ "$outage_cnt" -lt 2 ]; then
  echo "FAIL: expected >= 2 outage rows, got $outage_cnt" >&2
  exit 1
fi
bad_outage="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT COUNT(*) FROM checks WHERE checked_at >= '${t_outage}'::timestamptz AND (ok IS NOT FALSE OR NOT (http_status IN (502, 503) OR (http_status IS NULL AND error IS NOT NULL)));")"
if [ "$bad_outage" != "0" ]; then
  echo "FAIL: outage window had $bad_outage unexpected rows" >&2
  exit 1
fi

echo "--- Part D: restart all replicas and confirm recovery ---"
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

t_recover="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT NOW();")"
ok_rec=0
for i in $(seq 1 15); do
  sleep 5
  ok_rec="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT COUNT(*) FROM checks WHERE checked_at >= '${t_recover}'::timestamptz AND ok = true;")"
  if [ "$ok_rec" -ge 1 ]; then
    break
  fi
done
echo "Recovery ok=true rows: $ok_rec"
if [ "$ok_rec" -lt 1 ]; then
  echo "FAIL: poller did not record recovery ok=true row within 75s" >&2
  exit 1
fi

echo "PASS: T3.2 degraded vs outage polling verified"
