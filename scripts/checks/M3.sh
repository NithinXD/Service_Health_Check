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

eval_dashboard() {
  node -e '
  const fs = require("node:fs");
  const vm = require("node:vm");
  const baseUrl = process.argv[1];
  const html = fs.readFileSync("web/index.html", "utf8");
  const match = html.match(/<script>([\s\S]*?)<\/script>/);
  if (!match) throw new Error("No <script> block");

  function makeEl(id) {
    const classes = new Set();
    const attrs = {};
    return {
      id,
      _className: "",
      _innerHTML: "",
      hidden: false,
      textContent: "",
      set innerHTML(v) {
        this._innerHTML = String(v);
        if (this._innerHTML === "") this.children = [];
      },
      get innerHTML() { return this._innerHTML; },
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
      },
      appendChild(child) { this.children.push(child); return child; },
      append(...nodes) { this.children.push(...nodes); },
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
    document: {
      getElementById: (id) => els[id] || makeEl(id),
      createElement: (tag) => makeEl(tag),
    },
    fetch: (url, opts) => {
      const p = globalThis.fetch(url.startsWith("/") ? baseUrl + url : url, opts);
      pending.push(p.catch(() => {}));
      return p;
    },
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

    console.log(JSON.stringify({
      heroClass: els["status-hero"].className,
      statusTitle: els["status-title"].textContent,
      warningVisible: els["poller-warning"].classList.contains("visible"),
      warningText: els["poller-warning"].textContent,
      gridSquares: els["daily-grid"].children.length,
      replicas: els["replicas-body"].children.map((tr) => ({
        replica: tr.dataset.replica,
        state: tr.dataset.state,
        statusText: tr.children[1].children[0].textContent,
      })),
    }));
  })();
  ' "$BASE_URL"
}

echo "=== M3 Step 1: All green with 3 replicas active + 30-day grid ==="
for i in $(seq 1 25); do
  s1="$(eval_dashboard)"
  if node -e '
    const d = JSON.parse(process.argv[1]);
    process.exit(
      d.heroClass.includes("up") &&
      !d.warningVisible &&
      d.gridSquares === 30 &&
      d.replicas.length === 3 &&
      d.replicas.every((r) => r.state === "active") ? 0 : 1
    );
  ' "$s1"; then
    break
  fi
  sleep 10
done
echo "$s1"
node -e '
const d = JSON.parse(process.argv[1]);
if (!d.heroClass.includes("up") || d.warningVisible || d.gridSquares !== 30 || !d.replicas.every((r) => r.state === "active")) {
  throw new Error("Step 1 failed: " + process.argv[1]);
}
' "$s1"

echo "=== M3 Step 2: Stop api2 -> service green, server2 amber ==="
docker compose stop api2
for i in $(seq 1 26); do
  s2="$(eval_dashboard)"
  if node -e '
    const d = JSON.parse(process.argv[1]);
    const r2 = d.replicas.find((r) => r.replica === "server2");
    process.exit(r2 && r2.state === "amber" ? 0 : 1);
  ' "$s2"; then
    break
  fi
  sleep 30
done
echo "$s2"
node -e '
const d = JSON.parse(process.argv[1]);
const r2 = d.replicas.find((r) => r.replica === "server2");
if (!d.heroClass.includes("up") || !r2 || r2.state !== "amber") {
  throw new Error("Step 2 failed: " + process.argv[1]);
}
' "$s2"

echo "=== M3 Step 3: Full outage -> service red while static page still loads ==="
docker compose stop api1 api3
[ "$(curl -s -o /dev/null -w '%{http_code}' "${BASE_URL}/")" = "200" ]
s3="$(eval_dashboard)"
echo "$s3"
node -e '
const d = JSON.parse(process.argv[1]);
if (!d.heroClass.includes("down")) throw new Error("Step 3 failed: " + process.argv[1]);
' "$s3"

echo "=== M3 Step 4: Recovery -> service green and all 3 replicas active ==="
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
for i in $(seq 1 25); do
  s4="$(eval_dashboard)"
  if node -e '
    const d = JSON.parse(process.argv[1]);
    process.exit(d.heroClass.includes("up") && d.replicas.length === 3 && d.replicas.every((r) => r.state === "active") ? 0 : 1);
  ' "$s4"; then
    break
  fi
  sleep 10
done
echo "$s4"
node -e '
const d = JSON.parse(process.argv[1]);
if (!d.heroClass.includes("up") || d.replicas.length !== 3 || !d.replicas.every((r) => r.state === "active")) {
  throw new Error("Step 4 failed: " + process.argv[1]);
}
' "$s4"

echo "=== M3 Step 5: Stop poller >3m -> warning shows, then clears on restart ==="
docker compose stop poller
sleep 190
s5="$(eval_dashboard)"
echo "$s5"
node -e '
const d = JSON.parse(process.argv[1]);
if (!d.warningVisible) throw new Error("Step 5 warning did not show: " + process.argv[1]);
' "$s5"

docker compose start poller
for i in $(seq 1 20); do
  s6="$(eval_dashboard)"
  if node -e 'process.exit(JSON.parse(process.argv[1]).warningVisible ? 1 : 0)' "$s6"; then
    break
  fi
  sleep 2
done
echo "$s6"
node -e '
const d = JSON.parse(process.argv[1]);
if (d.warningVisible) throw new Error("Step 5 warning did not clear: " + process.argv[1]);
' "$s6"

echo "PASS: M3 Public dashboard gate passed"
