#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/../.."
set -a
[ -f .env ] && . ./.env
set +a

NGINX_PORT="${NGINX_PORT:-8081}"
BASE_URL="http://localhost:${NGINX_PORT}"

cleanup() {
  docker compose start api2 >/dev/null 2>&1 || true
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

eval_replicas_dom() {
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
    for (let i = 0; i < 40; i++) {
      await Promise.all(pending.splice(0));
      await new Promise((r) => setTimeout(r, 50));
      if (els["replicas-body"].children.length >= 3 && els["status-title"].textContent !== "Checking service status..." && pending.length === 0) {
        break;
      }
    }

    const summarize = () => els["replicas-body"].children.map((tr) => ({
      replica: tr.dataset.replica,
      state: tr.dataset.state,
      className: tr.className,
      statusText: tr.children[1].children[0].textContent,
      checks: tr.children[2].textContent,
      lastSeen: tr.children[3].textContent,
    }));

    const liveRows = summarize();

    // Also verify "not seen" rendering when a configured replica is absent
    ctx.renderReplicas([{ served_by: "server1", checks: 5, last_seen: new Date().toISOString() }]);
    const partialRows = summarize();

    console.log(JSON.stringify({
      heroClass: els["status-hero"].className,
      replicas: liveRows,
      partialReplicas: partialRows,
    }));
  })();
  ' "$BASE_URL"
}

echo "--- Step 1: Ensure all 3 replicas are recently seen ---"
for i in $(seq 1 25); do
  out1="$(eval_replicas_dom)"
  if node -e '
    const d = JSON.parse(process.argv[1]);
    const ok = d.heroClass.includes("up") &&
      d.replicas.length === 3 &&
      d.replicas.every((r) => r.state === "active" && Number(r.checks) >= 1) &&
      d.partialReplicas.find((r) => r.replica === "server2").statusText === "not seen";
    process.exit(ok ? 0 : 1);
  ' "$out1"; then
    break
  fi
  sleep 10
done
echo "$out1"
node -e '
const d = JSON.parse(process.argv[1]);
if (!d.heroClass.includes("up")) throw new Error("expected green hero");
if (!d.replicas.every((r) => r.state === "active")) throw new Error("expected all 3 replicas active: " + process.argv[1]);
if (d.partialReplicas.find((r) => r.replica === "server2").statusText !== "not seen") throw new Error("expected not seen fallback");
' "$out1"

echo "--- Step 2: Stop api2, wait until server2 > 10m old (up to 12m) -> server2 turns amber while service stays green ---"
docker compose stop api2
for i in $(seq 1 26); do
  out2="$(eval_replicas_dom)"
  if node -e '
    const d = JSON.parse(process.argv[1]);
    const s2 = d.replicas.find((r) => r.replica === "server2");
    process.exit(s2 && s2.state === "amber" ? 0 : 1);
  ' "$out2"; then
    break
  fi
  echo "Waiting for server2 to cross 10m threshold (poll $i/26)..."
  sleep 30
done
echo "$out2"
node -e '
const d = JSON.parse(process.argv[1]);
if (!d.heroClass.includes("up")) throw new Error("expected service indicator to stay green: " + d.heroClass);
const s2 = d.replicas.find((r) => r.replica === "server2");
if (!s2 || s2.state !== "amber" || !s2.className.includes("amber")) {
  throw new Error("expected server2 to turn amber: " + JSON.stringify(s2));
}
const s1 = d.replicas.find((r) => r.replica === "server1");
const s3 = d.replicas.find((r) => r.replica === "server3");
if (s1.state !== "active" || s3.state !== "active") {
  throw new Error("expected server1 and server3 to stay active: " + JSON.stringify({ s1, s3 }));
}
' "$out2"

echo "PASS: T4.3 replicas-seen panel shows active, not seen, and amber >10m while service stays green"
