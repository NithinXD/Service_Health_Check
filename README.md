# Uptime Monitor (Service-Level via Load Balancer)

Service-level uptime monitor that polls `/health` through an nginx load balancer every 60 seconds, records every check (including `served_by`, latency, status, and errors) in PostgreSQL, and serves a static dashboard and admin UI.

## Architecture

- **`db` (Postgres 16):** Stores `targets`, `checks`, and `settings` (initialized from `db/init.sql`).
- **`api1`, `api2`, `api3` (Node 20 + Fastify):** Three stateless replicas differing only by `SERVER_NAME` (`server1`, `server2`, `server3`). Each exposes `/health` (with `X-Served-By`), public status APIs, and JWT-protected admin APIs.
- **`nginx` (official `nginx:alpine`, `worker_processes 1`):** Serves static files (`web/`) at `/`, round-robins `/health` and `/api/` across `api1`–`api3`, fails over around dead replicas (`max_fails=1 fail_timeout=5s`), passes `X-Served-By` through, and rate-limits `POST /api/admin/login` (`5r/m`, burst 4 -> HTTP `429`).
- **`poller` (Node 20):** Polls enabled targets concurrently every `interval_seconds` using `AbortSignal.timeout(timeout_ms)`, writes one `checks` row per target, updates `settings.last_cycle_at`, and prunes rows older than `retention_days` on startup and every 24h.

## Quick Start (One Command After `.env`)

1. Copy `.env.example` to `.env` and fill in strong random secrets (`JWT_SECRET` is shared across `api1`, `api2`, and `api3`):

   ```bash
   cp .env.example .env
   ```

2. Build and start the entire stack:

   ```bash
   docker compose up -d --build
   ```

3. Open the dashboard and admin UI (default `NGINX_PORT=8081`):
   - Public dashboard: `http://localhost:8081/`
   - Admin page: `http://localhost:8081/admin.html`

> **Replica list configuration:** The "Replicas Seen" panel in `web/index.html` reads `CONFIGURED_REPLICAS` at the top of its `<script>` (`['server1', 'server2', 'server3']`). Update that constant if you change `SERVER_NAME` values or replica count in `docker-compose.yml`.

## Running Checks

Executable verification scripts live under `scripts/checks/`:

- Foundation & API: `T0.1.sh`, `T0.2.sh`, `T1.1.sh`–`T1.5.sh`, `M1.sh`
- Load balancer & Poller: `T2.1.sh`–`T2.3.sh`, `T3.1.sh`–`T3.4.sh`, `M2.sh`
- Web dashboard & Admin: `T4.1.sh`–`T4.3.sh`, `M3.sh`, `T5.1.sh`–`T5.4.sh`, `M4.sh`
- Hardening & Final acceptance: `T6.1.sh`–`T6.3.sh`

Run any script from Git Bash / bash:

```bash
./scripts/checks/T2.3.sh
```

## Pointing at Real Infrastructure

1. Log in to `/admin.html` with `ADMIN_PASSWORD`.
2. Add external `http://` or `https://` targets in the **Monitored Targets** section (or via `POST /api/admin/targets`).
3. Prefer **Disable** over **Delete** when pausing checks for a target—deleting a target cascades and deletes all of its historical rows in `checks`.
4. Tune `interval_seconds`, `timeout_ms`, `retention_days`, and `failure_threshold` under **Poller & Retention Settings**.
5. For production monitoring of public endpoints (including DNS, TLS, and external network paths), run the poller outside the target infrastructure and point targets at the public URL.

## Production & TLS Security Notes

- **Never serve the admin UI or `/api/admin/*` over plain HTTP in production.** Admin login transmits `ADMIN_PASSWORD` and receives a Bearer JWT (`8h` expiry, stored in memory in `web/admin.html`). Always terminate TLS (`HTTPS`) in front of or on nginx in production.
- **Keep `.env` out of version control.** `.gitignore` excludes `.env`; use a unique random `JWT_SECRET` (identical across all API replicas) and strong `ADMIN_PASSWORD` / `POSTGRES_PASSWORD`.
- **Rate limiting:** `nginx.conf` applies `limit_req` (`5r/m`, `burst=4 nodelay`, returning `429`) on `/api/admin/login`. If deployed behind an upstream CDN/proxy, configure `set_real_ip_from` / `real_ip_header` so per-IP rate limiting reflects client IPs rather than the proxy IP.

## Open Questions

- Should the poller target the public URL instead of the internal `http://nginx/health`?
- Do you want per-replica direct checks as well (`T6.4`)?
- Are alerts (email or webhook) wanted in a later phase?
- Should host port `NGINX_PORT` remain `8081` or switch to `8080` once the existing stack on `8080` is stopped?
