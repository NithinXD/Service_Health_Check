import { pathToFileURL } from 'node:url';
import pg from 'pg';

const { Pool } = pg;

const DEFAULT_INTERVAL_SECONDS = 60;
const DEFAULT_TIMEOUT_MS = 5000;
const DEFAULT_RETENTION_DAYS = 90;
const RETENTION_INTERVAL_MS = 24 * 60 * 60 * 1000;

let pool = null;
let stopping = false;
let sleepController = null;
let lastRetentionAt = 0;

function formatErrorName(err) {
  if (!err) return 'Error';
  if (err.name === 'TimeoutError' || err.name === 'AbortError') {
    return err.name;
  }
  if (err.cause?.code) {
    return String(err.cause.code);
  }
  if (Array.isArray(err.cause?.errors) && err.cause.errors[0]?.code) {
    return String(err.cause.errors[0].code);
  }
  return err.name || 'Error';
}

export async function checkOne(target, timeoutMs) {
  const start = performance.now();
  try {
    const res = await fetch(target.health_url, {
      signal: AbortSignal.timeout(timeoutMs),
    });
    await res.body?.cancel().catch(() => {});
    const latencyMs = Math.max(0, Math.round(performance.now() - start));
    const httpStatus = res.status;
    const ok = httpStatus === 200;
    const servedBy = res.headers.get('x-served-by') || null;
    return {
      targetId: target.id,
      ok,
      httpStatus,
      latencyMs,
      error: null,
      servedBy,
    };
  } catch (err) {
    const latencyMs = Math.max(0, Math.round(performance.now() - start));
    return {
      targetId: target.id,
      ok: false,
      httpStatus: null,
      latencyMs,
      error: formatErrorName(err),
      servedBy: null,
    };
  }
}

function parsePositiveInt(val, fallback) {
  const num = typeof val === 'number' ? val : Number.parseInt(String(val), 10);
  return Number.isInteger(num) && num >= 1 ? num : fallback;
}

async function loadSettings() {
  const { rows } = await pool.query(
    "SELECT key, value FROM settings WHERE key IN ('interval_seconds', 'timeout_ms', 'retention_days')"
  );
  const map = Object.fromEntries(rows.map((r) => [r.key, r.value]));
  return {
    intervalSeconds: parsePositiveInt(map.interval_seconds, DEFAULT_INTERVAL_SECONDS),
    timeoutMs: parsePositiveInt(map.timeout_ms, DEFAULT_TIMEOUT_MS),
    retentionDays: parsePositiveInt(map.retention_days, DEFAULT_RETENTION_DAYS),
  };
}

async function maybeCleanupRetention(retentionDays) {
  const now = Date.now();
  if (lastRetentionAt !== 0 && now - lastRetentionAt < RETENTION_INTERVAL_MS) {
    return;
  }
  await pool.query(
    "DELETE FROM checks WHERE checked_at < NOW() - ($1::int * INTERVAL '1 day')",
    [retentionDays]
  );
  lastRetentionAt = now;
}

async function cycle() {
  const { intervalSeconds, timeoutMs, retentionDays } = await loadSettings();
  await maybeCleanupRetention(retentionDays);
  const checkedAt = new Date();
  const { rows: targets } = await pool.query(
    'SELECT id, name, health_url FROM targets WHERE enabled = true ORDER BY id ASC'
  );

  if (targets.length > 0) {
    const results = await Promise.all(
      targets.map((target) => checkOne(target, timeoutMs))
    );

    const values = [];
    const placeholders = results.map((r, idx) => {
      const base = idx * 7;
      values.push(
        r.targetId,
        checkedAt,
        r.ok,
        r.httpStatus,
        r.latencyMs,
        r.error,
        r.servedBy
      );
      return `($${base + 1}, $${base + 2}, $${base + 3}, $${base + 4}, $${base + 5}, $${base + 6}, $${base + 7})`;
    });

    await pool.query(
      `INSERT INTO checks (target_id, checked_at, ok, http_status, latency_ms, error, served_by)
       VALUES ${placeholders.join(', ')}`,
      values
    );
  }

  await pool.query(
    `INSERT INTO settings (key, value)
     VALUES ('last_cycle_at', to_jsonb($1::text))
     ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value`,
    [new Date().toISOString()]
  );

  return intervalSeconds;
}

function sleep(ms) {
  return new Promise((resolve) => {
    sleepController = new AbortController();
    const timer = setTimeout(() => {
      sleepController = null;
      resolve();
    }, ms);
    sleepController.signal.addEventListener(
      'abort',
      () => {
        clearTimeout(timer);
        sleepController = null;
        resolve();
      },
      { once: true }
    );
  });
}

async function main() {
  const databaseUrl = process.env.DATABASE_URL;
  if (!databaseUrl) {
    throw new Error('DATABASE_URL environment variable is required');
  }

  pool = new Pool({
    connectionString: databaseUrl,
    max: 5,
    connectionTimeoutMillis: 2000,
  });

  pool.on('error', (err) => {
    console.error('unexpected pg pool error:', err);
  });

  let intervalSeconds = DEFAULT_INTERVAL_SECONDS;
  while (!stopping) {
    const cycleStart = Date.now();
    try {
      intervalSeconds = await cycle();
    } catch (err) {
      console.error('poller cycle failed:', err);
    }
    if (stopping) break;
    const elapsedMs = Date.now() - cycleStart;
    const delayMs = Math.max(1000, intervalSeconds * 1000 - elapsedMs);
    await sleep(delayMs);
  }
  await pool.end();
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const shutdown = () => {
    stopping = true;
    sleepController?.abort();
  };

  process.on('SIGTERM', shutdown);
  process.on('SIGINT', shutdown);

  await main();
}
