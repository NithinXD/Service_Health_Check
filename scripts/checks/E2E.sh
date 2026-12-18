#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/../.."
set -a
[ -f .env ] && . ./.env
set +a

NGINX_PORT="${NGINX_PORT:-8081}"
BASE_URL="http://localhost:${NGINX_PORT}"

cleanup() {
  docker compose start db api1 api2 api3 nginx poller >/dev/null 2>&1 || true
  docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "UPDATE settings SET value='60' WHERE key='interval_seconds';" >/dev/null 2>&1 || true
}
trap cleanup EXIT

eval_dashboard() {
  node -e '
  const fs = require("node:fs");
  const vm = require("node:vm");
  const baseUrl = process.argv[1];
  const html = fs.readFileSync("web/index.html", "utf8");
  const match = html.match(/<script>([\s\S]*?)<\/script>/);
  function makeEl(id) {
    const classes = new Set();
    const attrs = {};
    return {
      id, _className: "", _innerHTML: "", hidden: false, textContent: "", children: [], style: {}, dataset: {},
      set innerHTML(v) { this._innerHTML = String(v); if (this._innerHTML === "") this.children = []; },
      get innerHTML() { return this._innerHTML; },
      set className(v) { this._className = String(v); classes.clear(); for (const c of this._className.split(/\s+/).filter(Boolean)) classes.add(c); },
      get className() { return this._className; },
      classList: { add: (...cs) => cs.forEach((c) => classes.add(c)), remove: (...cs) => cs.forEach((c) => classes.delete(c)), contains: (c) => classes.has(c) },
      appendChild(c) { this.children.push(c); return c; },
      append(...cs) { this.children.push(...cs); },
      setAttribute(k, v) { attrs[k] = String(v); },
      getAttribute(k) { return attrs[k]; },
      addEventListener() {},
    };
  }
  const els = {
    "status-hero": makeEl("status-hero"),
    "status-title": makeEl("status-title"),
    "status-detail": makeEl("status-detail"),
    "poller-warning": makeEl("poller-warning"),
    "refresh-meta": makeEl("refresh-meta"),
    "daily-grid": makeEl("daily-grid"),
    "grid-tooltip": makeEl("grid-tooltip"),
    "replicas-body": makeEl("replicas-body"),
    "targets-card": makeEl("targets-card"),
    "targets-body": makeEl("targets-body"),
  };
  const pending = [];
  const ctx = {
    console, Date, Math, Array, Object, Number, String, Boolean, JSON, Map, Set, Error, Promise,
    window: { innerWidth: 1200 },
    document: { getElementById: (id) => els[id] || makeEl(id), createElement: (tag) => makeEl(tag) },
    fetch: (url, opts) => { const p = globalThis.fetch(url.startsWith("/") ? baseUrl + url : url, opts); pending.push(p.catch(() => {})); return p; },
    setInterval: () => 1,
    clearInterval: () => {},
  };
  vm.runInNewContext(match[1], ctx);
  (async () => {
    for (let i = 0; i < 60; i++) {
      await Promise.all(pending.splice(0));
      await new Promise((r) => setTimeout(r, 50));
      const isDown = els["status-hero"].className.includes("down");
      const ready = els["status-title"].textContent !== "Checking service status..." &&
        (isDown || (els["daily-grid"].children.length === 30 && els["replicas-body"].children.length >= 3));
      if (ready && pending.length === 0) break;
    }
    const squares = els["daily-grid"].children;
    console.log(JSON.stringify({
      heroClass: els["status-hero"].className,
      warningVisible: els["poller-warning"].classList.contains("visible"),
      todaySquare: squares.length ? squares[squares.length - 1].dataset : null,
      replicas: els["replicas-body"].children.map((tr) => ({ replica: tr.dataset.replica, state: tr.dataset.state })),
    }));
  })();
  ' "$BASE_URL"
}

echo "=== E2E 1: Clean down -v && up --build -d ==="
docker compose down -v
docker compose up --build -d

for i in $(seq 1 30); do
  code="$(curl -s -o /dev/null -w '%{http_code}' "${BASE_URL}/health" || true)"
  if [ "$code" = "200" ]; then break; fi
  sleep 1
done

echo "=== E2E 2: After 5 minutes: service green, today's square present, 3 replicas listed ==="
sleep 305
e2="$(eval_dashboard)"
echo "$e2"
node -e '
const d = JSON.parse(process.argv[1]);
const todayUtc = new Date().toISOString().slice(0, 10);
if (!d.heroClass.includes("up")) throw new Error("expected green service");
if (!d.todaySquare || d.todaySquare.day !== todayUtc || Number(d.todaySquare.total) < 5) throw new Error("bad today square: " + JSON.stringify(d.todaySquare));
if (d.replicas.length !== 3 || !d.replicas.every((r) => r.state === "active")) throw new Error("expected 3 active replicas");
' "$e2"

echo "=== E2E 3: Stop api2 -> service green, 30 /health return 200, after >10m server2 amber ==="
docker compose stop api2
for i in $(seq 1 30); do
  code="$(curl -s -o /dev/null -w '%{http_code}' "${BASE_URL}/health")"
  [ "$code" = "200" ]
done
echo "30/30 /health returned 200 with api2 stopped"

for i in $(seq 1 26); do
  e3="$(eval_dashboard)"
  if node -e 'const d = JSON.parse(process.argv[1]); process.exit(d.replicas.find((r) => r.replica === "server2")?.state === "amber" ? 0 : 1)' "$e3"; then
    break
  fi
  sleep 30
done
echo "$e3"
node -e '
const d = JSON.parse(process.argv[1]);
if (!d.heroClass.includes("up") || d.replicas.find((r) => r.replica === "server2")?.state !== "amber") {
  throw new Error("expected green hero and server2 amber");
}
' "$e3"

echo "=== E2E 4: Start api2 -> server2 returns to active ==="
docker compose start api2
for i in $(seq 1 25); do
  e4="$(eval_dashboard)"
  if node -e 'const d = JSON.parse(process.argv[1]); process.exit(d.replicas.every((r) => r.state === "active") ? 0 : 1)' "$e4"; then
    break
  fi
  sleep 10
done
echo "$e4"
node -e '
const d = JSON.parse(process.argv[1]);
if (!d.replicas.every((r) => r.state === "active")) throw new Error("server2 did not recover");
' "$e4"

echo "=== E2E 5: Stop all 3 replicas for 2m -> service red, today square shows downtime, restart recovers ==="
docker compose stop api1 api2 api3
sleep 125
e5="$(eval_dashboard)"
echo "$e5"
node -e 'if (!JSON.parse(process.argv[1]).heroClass.includes("down")) throw new Error("expected red during outage");' "$e5"

docker compose start api1 api2 api3
for svc in api1 api2 api3; do
  for i in $(seq 1 30); do
    if [ "$(docker compose ps --format "{{.Health}}" "$svc" 2>/dev/null || true)" = "healthy" ]; then break; fi
    sleep 1
  done
done
for i in $(seq 1 20); do
  e5r="$(eval_dashboard)"
  if node -e 'const d = JSON.parse(process.argv[1]); process.exit(d.heroClass.includes("up") && Number(d.todaySquare?.failed || 0) >= 2 ? 0 : 1)' "$e5r"; then
    break
  fi
  sleep 5
done
echo "Recovered + today square: $e5r"
node -e '
const d = JSON.parse(process.argv[1]);
if (!d.heroClass.includes("up") || Number(d.todaySquare?.failed || 0) < 2 || d.todaySquare?.state !== "yellow") {
  throw new Error("expected recovered green and yellow today square with failed>=2: " + process.argv[1]);
}
' "$e5r"

echo "=== E2E 6: Stop poller -> 3-4m stale warning shows, gap has 0 inserted rows, restart clears ==="
docker compose stop poller
t_gap="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT NOW();")"
sleep 190
e6="$(eval_dashboard)"
gap_rows="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT COUNT(*) FROM checks WHERE checked_at >= '${t_gap}'::timestamptz;")"
echo "$e6 (gap rows=$gap_rows)"
[ "$gap_rows" = "0" ]
node -e 'if (!JSON.parse(process.argv[1]).warningVisible) throw new Error("expected stale warning");' "$e6"

docker compose start poller
for i in $(seq 1 20); do
  e6r="$(eval_dashboard)"
  if node -e 'process.exit(JSON.parse(process.argv[1]).warningVisible ? 1 : 0)' "$e6r"; then break; fi
  sleep 2
done
node -e 'if (JSON.parse(process.argv[1]).warningVisible) throw new Error("warning did not clear");' "$e6r"

echo "=== E2E 7: Admin login, set interval to 30 -> rows arrive every ~30s with no restart ==="
poller_cid_before="$(docker compose ps -q poller)"
login_resp="$(curl -sf -X POST -H 'Content-Type: application/json' -d "{\"password\":\"${ADMIN_PASSWORD}\"}" "${BASE_URL}/api/admin/login")"
TOKEN="$(node -e 'console.log(JSON.parse(process.argv[1]).token)' "$login_resp")"
curl -sf -X PUT -H "Authorization: Bearer ${TOKEN}" -H 'Content-Type: application/json' -d '{"interval_seconds":30}' "${BASE_URL}/api/admin/settings" >/dev/null

# Wait for existing sleep to finish, then observe 2 cycles in 65s
t_wait="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT NOW();")"
for i in $(seq 1 35); do
  if [ "$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT COUNT(*) FROM checks WHERE checked_at >= '${t_wait}'::timestamptz;")" -ge 1 ]; then
    break
  fi
  sleep 2
done
t_30="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT NOW();")"
sleep 65
cnt30="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT COUNT(*) FROM checks WHERE checked_at >= '${t_30}'::timestamptz;")"
echo "30s cadence rows in 65s: $cnt30"
[ "$cnt30" -ge 2 ]
[ "$poller_cid_before" = "$(docker compose ps -q poller)" ]

echo "=== E2E 8: Stop nginx -> dashboard unreachable, poller records failure, restart recovers ==="
docker compose stop nginx
if curl -sf -m 3 "${BASE_URL}/" >/dev/null 2>&1; then
  echo "FAIL: expected dashboard unreachable when nginx stopped" >&2
  exit 1
fi
t_ng="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT NOW();")"
fail_ng=0
for i in $(seq 1 20); do
  fail_ng="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT COUNT(*) FROM checks WHERE checked_at >= '${t_ng}'::timestamptz AND ok = false AND http_status IS NULL AND error IS NOT NULL;")"
  if [ "$fail_ng" -ge 1 ]; then break; fi
  sleep 3
done
echo "Failure rows recorded while nginx stopped: $fail_ng"
[ "$fail_ng" -ge 1 ]

docker compose start nginx
for i in $(seq 1 20); do
  if curl -sf "${BASE_URL}/health" >/dev/null 2>&1; then break; fi
  sleep 1
done
t_ng_rec="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT NOW();")"
rec_ng=0
for i in $(seq 1 20); do
  rec_ng="$(docker compose exec -T db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT COUNT(*) FROM checks WHERE checked_at >= '${t_ng_rec}'::timestamptz AND ok = true;")"
  if [ "$rec_ng" -ge 1 ]; then break; fi
  sleep 3
done
echo "Recovery ok=true rows after nginx start: $rec_ng"
[ "$rec_ng" -ge 1 ]

curl -sf -X PUT -H "Authorization: Bearer ${TOKEN}" -H 'Content-Type: application/json' -d '{"interval_seconds":60}' "${BASE_URL}/api/admin/settings" >/dev/null
echo "PASS: Final Section 9 End-to-End Acceptance Test passed"
