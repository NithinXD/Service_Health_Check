#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/../.."
set -a
[ -f .env ] && . ./.env
set +a

NGINX_PORT="${NGINX_PORT:-8081}"
BASE_URL="http://localhost:${NGINX_PORT}"

docker compose up -d db api1 api2 api3 nginx poller

for i in $(seq 1 30); do
  code="$(curl -s -o /dev/null -w '%{http_code}' "${BASE_URL}/health" || true)"
  if [ "$code" = "200" ]; then
    break
  fi
  sleep 1
done

curl -sf "${BASE_URL}/" | grep -q "Daily buckets are UTC"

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
  const listeners = {};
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
    },
    appendChild(child) { this.children.push(child); return child; },
    append(...nodes) { this.children.push(...nodes); },
    setAttribute(k, v) { attrs[k] = String(v); },
    getAttribute(k) { return attrs[k]; },
    addEventListener(ev, fn) { (listeners[ev] ||= []).push(fn); },
    trigger(ev) { (listeners[ev] || []).forEach((fn) => fn()); },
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
    if (els["daily-grid"].children.length === 30 && pending.length === 0) break;
  }

  const squares = els["daily-grid"].children;
  if (squares.length !== 30) throw new Error("expected 30 squares, got " + squares.length);

  const todayUtc = new Date().toISOString().slice(0, 10);
  const todaySq = squares[squares.length - 1];
  const earlierSq = squares[0];
  console.log("Earliest square:", earlierSq.dataset, earlierSq.getAttribute("title"));
  console.log("Today square:", todaySq.dataset, todaySq.getAttribute("title"));

  if (todaySq.dataset.day !== todayUtc) throw new Error("expected last square to be today UTC: " + todaySq.dataset.day);
  if (Number(todaySq.dataset.total) < 1) throw new Error("expected today square to have >=1 check");
  if (!todaySq.getAttribute("title").includes(todayUtc) || !todaySq.getAttribute("title").includes("min down") || !todaySq.getAttribute("title").includes("checks")) {
    throw new Error("tooltip missing date, min down, or checks: " + todaySq.getAttribute("title"));
  }

  todaySq.trigger("mouseenter");
  if (!els["grid-tooltip"].classList.contains("visible") || !els["grid-tooltip"].textContent.includes(todayUtc)) {
    throw new Error("hover tooltip did not activate");
  }

  if (earlierSq.dataset.state !== "nodata" || !earlierSq.className.includes("nodata")) {
    throw new Error("expected earlier day to be grey nodata, got " + earlierSq.className);
  }

  // Verify colour classification rules: nodata, green (0 failed), yellow (1..9 failed), red (10+ failed)
  if (ctx.classifyDaySquare({ failed: 0, total: 0 }) !== "nodata") throw new Error("nodata rule failed");
  if (ctx.classifyDaySquare({ failed: 0, total: 5 }) !== "green") throw new Error("green rule failed");
  if (ctx.classifyDaySquare({ failed: 1, total: 5 }) !== "yellow") throw new Error("yellow(1) rule failed");
  if (ctx.classifyDaySquare({ failed: 9, total: 10 }) !== "yellow") throw new Error("yellow(9) rule failed");
  if (ctx.classifyDaySquare({ failed: 10, total: 10 }) !== "red") throw new Error("red(10) rule failed");

  console.log("PASS: T4.2 30-day UTC daily grid, colors, and hover tooltips verified");
})();
' "$BASE_URL"
