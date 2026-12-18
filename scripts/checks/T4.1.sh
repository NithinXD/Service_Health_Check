#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/../.."
set -a
[ -f .env ] && . ./.env
set +a

NGINX_PORT="${NGINX_PORT:-8081}"
BASE_URL="http://localhost:${NGINX_PORT}"

cleanup() {
  docker compose start api1 api2 api3 poller >/dev/null 2>&1 || true
}
trap cleanup EXIT

docker compose up -d db api1 api2 api3 nginx poller

for i in $(seq 1 30); do
  code="$(curl -s -o /dev/null -w '%{http_code}' "${BASE_URL}/health" || true)"
  if [ "$code" = "200" ]; then
    break
  fi
  sleep 1
done

# Helper: run web/index.html script against live BASE_URL and inspect rendered DOM state
eval_index_dom() {
  node -e '
  const fs = require("node:fs");
  const vm = require("node:vm");
  const baseUrl = process.argv[1];
  const html = fs.readFileSync("web/index.html", "utf8");
  const match = html.match(/<script>([\s\S]*?)<\/script>/);
  if (!match) throw new Error("No <script> block in web/index.html");

  function makeEl(id) {
    const classes = new Set();
    return {
      id,
      _className: "",
      hidden: false,
      textContent: "",
      innerHTML: "",
      children: [],
      style: {},
      dataset: {},
      set className(v) {
        this._className = String(v);
        classes.clear();
        for (const c of this._className.split(/\s+/).filter(Boolean)) classes.add(c);
      },
      get className() { return this._className; },
      classList: {
        add: (...cs) => cs.forEach((c) => classes.add(c)),
        remove: (...cs) => cs.forEach((c) => classes.delete(c)),
        contains: (c) => classes.has(c),
        toArray: () => [...classes],
      },
      appendChild(child) { this.children.push(child); return child; },
      append(...nodes) { this.children.push(...nodes); },
      setAttribute(k, v) { this[k] = v; },
      addEventListener() {},
    };
  }

  const els = {
    "status-hero": makeEl("status-hero"),
    "status-title": makeEl("status-title"),
    "status-detail": makeEl("status-detail"),
    "poller-warning": makeEl("poller-warning"),
    "refresh-meta": makeEl("refresh-meta"),
    "targets-card": makeEl("targets-card"),
    "targets-body": makeEl("targets-body"),
  };

  let intervalRegistered = null;
  const pending = [];
  const ctx = {
    console,
    Date,
    Math,
    Array,
    Object,
    Number,
    String,
    Boolean,
    JSON,
    Map,
    Set,
    Error,
    document: {
      getElementById: (id) => els[id] || makeEl(id),
      createElement: (tag) => makeEl(tag),
    },
    fetch: (url, opts) => {
      const p = globalThis.fetch(url.startsWith("/") ? baseUrl + url : url, opts);
      pending.push(p.catch(() => {}));
      return p;
    },
    setInterval: (fn, ms) => { intervalRegistered = ms; return 1; },
    clearInterval: () => {},
  };

  vm.runInNewContext(match[1], ctx);
  (async () => {
    for (let i = 0; i < 40; i++) {
      await Promise.all(pending.splice(0));
      await new Promise((r) => setTimeout(r, 50));
      if (els["status-title"].textContent !== "Checking service status..." && pending.length === 0) {
        break;
      }
    }
    console.log(JSON.stringify({
      heroClass: els["status-hero"].className,
      statusTitle: els["status-title"].textContent,
      statusDetail: els["status-detail"].textContent,
      warningVisible: els["poller-warning"].classList.contains("visible"),
      warningText: els["poller-warning"].textContent,
      intervalMs: intervalRegistered,
    }));
  })();
  ' "$BASE_URL"
}

echo "--- Step 1: Live green state ---"
curl -sf "${BASE_URL}/" | grep -q "Service Uptime Monitor"
for i in $(seq 1 15); do
  s1="$(eval_index_dom)"
  if node -e 'const s = JSON.parse(process.argv[1]); process.exit(s.heroClass.includes("up") && !s.warningVisible ? 0 : 1)' "$s1"; then
    break
  fi
  sleep 5
done
echo "$s1"
node -e '
const s = JSON.parse(process.argv[1]);
if (!s.heroClass.includes("up") || s.warningVisible) throw new Error("expected green up and no warning: " + process.argv[1]);
if (s.intervalMs !== 60000) throw new Error("expected 60000ms refresh interval");
' "$s1"

echo "--- Step 2: Stop all 3 replicas -> page still loads (200) and status turns red ---"
docker compose stop api1 api2 api3
page_code="$(curl -s -o /dev/null -w '%{http_code}' "${BASE_URL}/")"
[ "$page_code" = "200" ]
s2="$(eval_index_dom)"
echo "$s2"
node -e '
const s = JSON.parse(process.argv[1]);
if (!s.heroClass.includes("down")) throw new Error("expected red down on full outage: " + process.argv[1]);
' "$s2"

echo "--- Step 3: Restart replicas -> returns to green ---"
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
# Wait up to 65s for a fresh ok=true cycle if last row was outage
for i in $(seq 1 15); do
  s3="$(eval_index_dom)"
  if node -e 'process.exit(JSON.parse(process.argv[1]).heroClass.includes("up") ? 0 : 1)' "$s3"; then
    break
  fi
  sleep 5
done
echo "$s3"
node -e '
const s = JSON.parse(process.argv[1]);
if (!s.heroClass.includes("up")) throw new Error("expected green recovery: " + process.argv[1]);
' "$s3"

echo "--- Step 4: Stop poller for >3 minutes -> stale warning appears, then clears on restart ---"
docker compose stop poller
echo "Waiting 190s so poller heartbeat becomes >3 minutes old..."
sleep 190
s4="$(eval_index_dom)"
echo "$s4"
node -e '
const s = JSON.parse(process.argv[1]);
if (!s.warningVisible) throw new Error("expected stale poller warning to be visible: " + process.argv[1]);
' "$s4"

docker compose start poller
for i in $(seq 1 20); do
  s5="$(eval_index_dom)"
  if node -e 'process.exit(JSON.parse(process.argv[1]).warningVisible ? 1 : 0)' "$s5"; then
    break
  fi
  sleep 2
done
echo "$s5"
node -e '
const s = JSON.parse(process.argv[1]);
if (s.warningVisible) throw new Error("expected stale poller warning to clear after restart: " + process.argv[1]);
' "$s5"

echo "PASS: T4.1 live status indicator and stale-poller warning verified"
