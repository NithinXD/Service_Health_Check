#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/../.."
set -a
[ -f .env ] && . ./.env
set +a

NGINX_PORT="${NGINX_PORT:-8081}"
BASE_URL="http://localhost:${NGINX_PORT}"

docker compose up -d db api1 api2 api3 nginx poller

cleanup() {
  node -e '
  const baseUrl = process.argv[1];
  const pw = process.argv[2];
  (async () => {
    const lr = await fetch(baseUrl + "/api/admin/login", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ password: pw }),
    });
    const { token } = await lr.json();
    await fetch(baseUrl + "/api/admin/settings", {
      method: "PUT",
      headers: { "Content-Type": "application/json", Authorization: "Bearer " + token },
      body: JSON.stringify({ interval_seconds: 60 }),
    });
    const tr = await fetch(baseUrl + "/api/admin/targets", {
      headers: { Authorization: "Bearer " + token },
    });
    for (const t of await tr.json()) {
      if (t.name !== "service") {
        await fetch(baseUrl + "/api/admin/targets/" + t.id, {
          method: "DELETE",
          headers: { Authorization: "Bearer " + token },
        });
      }
    }
  })().catch(() => {});
  ' "$BASE_URL" "$ADMIN_PASSWORD" >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "--- Step 1: admin.html serves 200 and does not use localStorage/sessionStorage ---"
admin_html="$(curl -sf "${BASE_URL}/admin.html")"
echo "$admin_html" | grep -q "Uptime Monitor Admin"
if echo "$admin_html" | grep -Eq 'localStorage\.|sessionStorage\.'; then
  echo "FAIL: admin.html must keep token in memory, not localStorage/sessionStorage" >&2
  exit 1
fi

echo "--- Step 2: Simulate admin.html flows (login -> change interval -> add/disable/delete target) & verify dashboard ---"
node -e '
const fs = require("node:fs");
const vm = require("node:vm");
const baseUrl = process.argv[1];
const adminPassword = process.argv[2];

const adminHtml = fs.readFileSync("web/admin.html", "utf8");
const adminScript = adminHtml.match(/<script>([\s\S]*?)<\/script>/)[1];

function makeEl(id) {
  const listeners = {};
  const classes = new Set();
  return {
    id,
    value: "",
    hidden: false,
    textContent: "",
    _innerHTML: "",
    children: [],
    dataset: {},
    style: {},
    set innerHTML(v) { this._innerHTML = String(v); if (this._innerHTML === "") this.children = []; },
    get innerHTML() { return this._innerHTML; },
    set className(v) {
      this._className = String(v);
      classes.clear();
      for (const c of this._className.split(/\s+/).filter(Boolean)) classes.add(c);
    },
    get className() { return this._className || ""; },
    classList: {
      add: (...cs) => cs.forEach((c) => classes.add(c)),
      remove: (...cs) => cs.forEach((c) => classes.delete(c)),
      contains: (c) => classes.has(c),
    },
    appendChild(c) { this.children.push(c); return c; },
    append(...cs) { this.children.push(...cs); },
    setAttribute() {},
    addEventListener(ev, fn) { (listeners[ev] ||= []).push(fn); },
    async triggerAsync(ev, eventObj = { preventDefault() {} }) {
      for (const fn of listeners[ev] || []) {
        await fn(eventObj);
      }
    },
  };
}

const adminEls = {
  "login-card": makeEl("login-card"),
  "admin-panel": makeEl("admin-panel"),
  "logout-btn": makeEl("logout-btn"),
  "login-form": makeEl("login-form"),
  "login-password": makeEl("login-password"),
  "login-msg": makeEl("login-msg"),
  "settings-form": makeEl("settings-form"),
  "settings-msg": makeEl("settings-msg"),
  "set-interval": makeEl("set-interval"),
  "set-timeout": makeEl("set-timeout"),
  "set-retention": makeEl("set-retention"),
  "set-threshold": makeEl("set-threshold"),
  "add-target-form": makeEl("add-target-form"),
  "new-target-name": makeEl("new-target-name"),
  "new-target-url": makeEl("new-target-url"),
  "targets-msg": makeEl("targets-msg"),
  "targets-body": makeEl("targets-body"),
};

const ctx = {
  console, Date, Math, Array, Object, Number, String, Boolean, JSON, Map, Set, Error, Promise,
  document: {
    getElementById: (id) => adminEls[id] || makeEl(id),
    createElement: (tag) => makeEl(tag),
  },
  fetch: (url, opts) => globalThis.fetch(url.startsWith("/") ? baseUrl + url : url, opts),
};

vm.runInNewContext(adminScript, ctx);

(async () => {
  // Login
  adminEls["login-password"].value = adminPassword;
  await adminEls["login-form"].triggerAsync("submit");
  if (!adminEls["login-card"].hidden || adminEls["admin-panel"].hidden) {
    throw new Error("Admin panel did not open after login");
  }
  if (adminEls["set-interval"].value !== "60") {
    throw new Error("Expected initial interval 60, got " + adminEls["set-interval"].value);
  }

  // Change interval to 30
  adminEls["set-interval"].value = "30";
  await adminEls["settings-form"].triggerAsync("submit");
  if (adminEls["settings-msg"].textContent !== "Settings saved.") {
    throw new Error("Settings save failed: " + adminEls["settings-msg"].textContent);
  }

  // Add target via admin form
  adminEls["new-target-name"].value = "admin-test-target";
  adminEls["new-target-url"].value = "http://nginx/health";
  await adminEls["add-target-form"].triggerAsync("submit");
  const addedRow = adminEls["targets-body"].children.find((r) => r.children[1].textContent === "admin-test-target");
  if (!addedRow) throw new Error("Added target did not render in targets table");

  // Confirm dashboard /api/status/current reflects the added target
  const cur1 = await (await globalThis.fetch(baseUrl + "/api/status/current")).json();
  if (!cur1.targets.some((t) => t.name === "admin-test-target")) {
    throw new Error("Dashboard /api/status/current missing added target");
  }

  // Disable target using the Disable button (confirms "Disable" wording)
  const disableBtn = addedRow.children[4].children.find((b) => b.textContent === "Disable");
  if (!disableBtn) throw new Error("Disable button not found");
  await disableBtn.triggerAsync("click");

  const cur2 = await (await globalThis.fetch(baseUrl + "/api/status/current")).json();
  if (cur2.targets.some((t) => t.name === "admin-test-target")) {
    throw new Error("Disabled target still in /api/status/current");
  }

  // Confirmed delete (first click shows Confirm Delete, second click deletes)
  const disabledRow = adminEls["targets-body"].children.find((r) => r.children[1].textContent === "admin-test-target");
  const delBtn = disabledRow.children[4].children.find((b) => b.textContent === "Delete");
  await delBtn.triggerAsync("click");
  const confirmRow = adminEls["targets-body"].children.find((r) => r.children[1].textContent === "admin-test-target");
  const confirmBtn = confirmRow.children[4].children.find((b) => b.textContent === "Confirm Delete");
  if (!confirmBtn) throw new Error("Confirm Delete button not shown on delete click");
  await confirmBtn.triggerAsync("click");

  if (adminEls["targets-body"].children.some((r) => r.children[1].textContent === "admin-test-target")) {
    throw new Error("Target still rendered after confirmed delete");
  }

  // Reset interval back to 60
  adminEls["set-interval"].value = "60";
  await adminEls["settings-form"].triggerAsync("submit");

  console.log("PASS: T5.4 admin page login, settings, add/disable/confirmed-delete verified");
})();
' "$BASE_URL" "$ADMIN_PASSWORD"
