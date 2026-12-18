import crypto from 'node:crypto';
import Fastify from 'fastify';
import fastifyJwt from '@fastify/jwt';
import pg from 'pg';

const { Pool } = pg;

const serverName = process.env.SERVER_NAME;
const databaseUrl = process.env.DATABASE_URL;
const jwtSecret = process.env.JWT_SECRET;
const adminPassword = process.env.ADMIN_PASSWORD;

if (!serverName) {
  throw new Error('SERVER_NAME environment variable is required');
}
if (!databaseUrl) {
  throw new Error('DATABASE_URL environment variable is required');
}
if (!jwtSecret) {
  throw new Error('JWT_SECRET environment variable is required');
}
if (!adminPassword) {
  throw new Error('ADMIN_PASSWORD environment variable is required');
}

const pool = new Pool({
  connectionString: databaseUrl,
  max: 5,
  connectionTimeoutMillis: 2000,
});

// Prevent unhandled error events from crashing the server when Postgres restarts or stops.
pool.on('error', (err) => {
  app.log.error({ err }, 'unexpected pg pool error');
});

const app = Fastify({ logger: true });

await app.register(fastifyJwt, {
  secret: jwtSecret,
  sign: { expiresIn: '8h' },
});

function verifyAdminPassword(candidate) {
  if (typeof candidate !== 'string' || candidate.length === 0) {
    return false;
  }
  const a = crypto.createHash('sha256').update(candidate).digest();
  const b = crypto.createHash('sha256').update(adminPassword).digest();
  return crypto.timingSafeEqual(a, b);
}

async function adminOnly(request, reply) {
  try {
    await request.jwtVerify();
  } catch {
    return reply.code(401).send({ error: 'Unauthorized' });
  }
}

function parseBoundedInt(raw, defaultValue, minValue, maxValue) {
  if (raw === undefined || raw === null || raw === '') {
    return defaultValue;
  }
  const parsed = Number.parseInt(String(raw), 10);
  if (!Number.isFinite(parsed)) {
    return defaultValue;
  }
  return Math.min(Math.max(parsed, minValue), maxValue);
}

app.get('/health', async (request, reply) => {
  reply.header('X-Served-By', serverName);
  try {
    await pool.query('SELECT 1');
    return reply.code(200).send({ status: 'ok', server: serverName });
  } catch (err) {
    request.log.warn({ err }, 'health check failed');
    return reply.code(503).send({ status: 'db_down', server: serverName });
  }
});

app.get('/api/status/current', async () => {
  const [heartbeatResult, targetsResult] = await Promise.all([
    pool.query("SELECT value FROM settings WHERE key = 'last_cycle_at'"),
    pool.query(`
      WITH threshold AS (
        SELECT GREATEST(
          1,
          COALESCE((SELECT (value)::int FROM settings WHERE key = 'failure_threshold'), 1)
        ) AS n
      )
      SELECT
        t.id,
        t.name,
        latest.ok AS latest_ok,
        latest.checked_at,
        latest.latency_ms,
        latest.served_by,
        COALESCE(recent.total_cnt, 0)::int AS recent_cnt,
        COALESCE(recent.fail_cnt, 0)::int AS recent_fail_cnt,
        COALESCE(recent.ok_cnt, 0)::int AS recent_ok_cnt,
        th.n AS threshold_n
      FROM targets t
      CROSS JOIN threshold th
      LEFT JOIN LATERAL (
        SELECT ok, checked_at, latency_ms, served_by
        FROM checks
        WHERE target_id = t.id
        ORDER BY checked_at DESC, id DESC
        LIMIT 1
      ) latest ON true
      LEFT JOIN LATERAL (
        SELECT
          COUNT(*) AS total_cnt,
          COUNT(*) FILTER (WHERE NOT ok) AS fail_cnt,
          COUNT(*) FILTER (WHERE ok) AS ok_cnt
        FROM (
          SELECT ok
          FROM checks
          WHERE target_id = t.id
          ORDER BY checked_at DESC, id DESC
          LIMIT (SELECT n FROM threshold)
        ) sub
      ) recent ON true
      WHERE t.enabled = true
      ORDER BY t.id ASC
    `),
  ]);

  const pollerLastCycle = heartbeatResult.rows[0]?.value ?? null;
  const targets = targetsResult.rows.map((row) => {
    let ok = null;
    if (row.recent_cnt > 0) {
      if (row.latest_ok === true) {
        ok = true;
      } else if (row.recent_fail_cnt >= row.threshold_n) {
        ok = false;
      } else if (row.recent_ok_cnt > 0) {
        ok = true;
      }
    }
    return {
      id: row.id,
      name: row.name,
      ok,
      checked_at: row.checked_at ?? null,
      latency_ms: row.latency_ms ?? null,
      served_by: row.served_by ?? null,
    };
  });

  return {
    poller_last_cycle: pollerLastCycle,
    targets,
  };
});

app.get('/api/status/daily', async (request) => {
  const days = parseBoundedInt(request.query?.days, 30, 1, 365);
  const result = await pool.query(
    `
      SELECT
        t.name,
        to_char((c.checked_at AT TIME ZONE 'UTC')::date, 'YYYY-MM-DD') AS day,
        COUNT(*) FILTER (WHERE NOT c.ok)::int AS failed,
        COUNT(*)::int AS total
      FROM checks c
      JOIN targets t ON t.id = c.target_id
      WHERE c.checked_at >= (
        date_trunc('day', NOW() AT TIME ZONE 'UTC') - (($1::int - 1) * INTERVAL '1 day')
      ) AT TIME ZONE 'UTC'
      GROUP BY t.name, (c.checked_at AT TIME ZONE 'UTC')::date
      ORDER BY day ASC, t.name ASC
    `,
    [days]
  );
  return result.rows;
});

app.get('/api/status/served-by', async (request) => {
  const hours = parseBoundedInt(request.query?.hours, 24, 1, 168);
  const result = await pool.query(
    `
      SELECT
        served_by,
        COUNT(*)::int AS checks,
        MAX(checked_at) AS last_seen
      FROM checks
      WHERE ok = true
        AND served_by IS NOT NULL
        AND checked_at >= NOW() - ($1::int * INTERVAL '1 hour')
      GROUP BY served_by
      ORDER BY served_by ASC
    `,
    [hours]
  );
  return result.rows;
});

app.post('/api/admin/login', async (request, reply) => {
  const password = request.body?.password;
  if (!verifyAdminPassword(password)) {
    return reply.code(401).send({ error: 'Invalid credentials' });
  }
  const token = app.jwt.sign({ role: 'admin' });
  return { token };
});

function isValidHttpUrl(raw) {
  if (typeof raw !== 'string' || raw.trim() === '') {
    return false;
  }
  try {
    const parsed = new URL(raw);
    return parsed.protocol === 'http:' || parsed.protocol === 'https:';
  } catch {
    return false;
  }
}

function parsePositiveId(raw) {
  const num = Number(raw);
  return Number.isInteger(num) && num >= 1 ? num : null;
}

const EDITABLE_SETTING_KEYS = [
  'interval_seconds',
  'timeout_ms',
  'retention_days',
  'failure_threshold',
];

async function fetchEditableSettings(client = pool) {
  const { rows } = await client.query(
    'SELECT key, value FROM settings WHERE key = ANY($1::text[])',
    [EDITABLE_SETTING_KEYS]
  );
  const out = {};
  for (const row of rows) {
    out[row.key] = Number(row.value);
  }
  return out;
}

app.get('/api/admin/settings', { preHandler: adminOnly }, async () => {
  return fetchEditableSettings();
});

app.put('/api/admin/settings', { preHandler: adminOnly }, async (request, reply) => {
  const body = request.body;
  if (!body || typeof body !== 'object' || Array.isArray(body)) {
    return reply.code(400).send({ error: 'Request body must be a JSON object' });
  }

  const entries = Object.entries(body);
  if (entries.length === 0) {
    return reply.code(400).send({ error: 'At least one setting key is required' });
  }

  for (const [key, val] of entries) {
    if (!EDITABLE_SETTING_KEYS.includes(key)) {
      return reply.code(400).send({ error: `Unknown setting key: ${key}` });
    }
    if (typeof val !== 'number' || !Number.isInteger(val) || val < 1) {
      return reply.code(400).send({ error: `${key} must be an integer >= 1` });
    }
  }

  const client = await pool.connect();
  try {
    await client.query('BEGIN');
    for (const [key, val] of entries) {
      await client.query(
        `INSERT INTO settings (key, value)
         VALUES ($1, to_jsonb($2::int))
         ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value`,
        [key, val]
      );
    }
    const updated = await fetchEditableSettings(client);
    await client.query('COMMIT');
    return updated;
  } catch (err) {
    await client.query('ROLLBACK');
    throw err;
  } finally {
    client.release();
  }
});

app.get('/api/admin/targets', { preHandler: adminOnly }, async () => {
  const { rows } = await pool.query(
    'SELECT id, name, health_url, enabled FROM targets ORDER BY id ASC'
  );
  return rows;
});

app.post('/api/admin/targets', { preHandler: adminOnly }, async (request, reply) => {
  const body = request.body;
  if (!body || typeof body !== 'object' || Array.isArray(body)) {
    return reply.code(400).send({ error: 'Request body must be a JSON object' });
  }
  const name = typeof body.name === 'string' ? body.name.trim() : '';
  if (!name) {
    return reply.code(400).send({ error: 'name is required' });
  }
  if (!isValidHttpUrl(body.health_url)) {
    return reply.code(400).send({ error: 'health_url must be a valid http(s) URL' });
  }
  if (body.enabled !== undefined && typeof body.enabled !== 'boolean') {
    return reply.code(400).send({ error: 'enabled must be a boolean' });
  }
  const enabled = body.enabled ?? true;
  const { rows } = await pool.query(
    `INSERT INTO targets (name, health_url, enabled)
     VALUES ($1, $2, $3)
     RETURNING id, name, health_url, enabled`,
    [name, body.health_url, enabled]
  );
  return reply.code(201).send(rows[0]);
});

app.put('/api/admin/targets/:id', { preHandler: adminOnly }, async (request, reply) => {
  const id = parsePositiveId(request.params?.id);
  if (!id) {
    return reply.code(400).send({ error: 'Invalid target id' });
  }
  const body = request.body;
  if (!body || typeof body !== 'object' || Array.isArray(body)) {
    return reply.code(400).send({ error: 'Request body must be a JSON object' });
  }

  const updates = [];
  const values = [];

  if (body.name !== undefined) {
    const name = typeof body.name === 'string' ? body.name.trim() : '';
    if (!name) {
      return reply.code(400).send({ error: 'name must be a non-empty string' });
    }
    values.push(name);
    updates.push(`name = $${values.length}`);
  }
  if (body.health_url !== undefined) {
    if (!isValidHttpUrl(body.health_url)) {
      return reply.code(400).send({ error: 'health_url must be a valid http(s) URL' });
    }
    values.push(body.health_url);
    updates.push(`health_url = $${values.length}`);
  }
  if (body.enabled !== undefined) {
    if (typeof body.enabled !== 'boolean') {
      return reply.code(400).send({ error: 'enabled must be a boolean' });
    }
    values.push(body.enabled);
    updates.push(`enabled = $${values.length}`);
  }

  if (updates.length === 0) {
    return reply.code(400).send({ error: 'No updatable fields provided' });
  }

  values.push(id);
  const { rows } = await pool.query(
    `UPDATE targets SET ${updates.join(', ')}
     WHERE id = $${values.length}
     RETURNING id, name, health_url, enabled`,
    values
  );
  if (rows.length === 0) {
    return reply.code(404).send({ error: 'Target not found' });
  }
  return rows[0];
});

app.delete('/api/admin/targets/:id', { preHandler: adminOnly }, async (request, reply) => {
  const id = parsePositiveId(request.params?.id);
  if (!id) {
    return reply.code(400).send({ error: 'Invalid target id' });
  }
  const { rows } = await pool.query(
    'DELETE FROM targets WHERE id = $1 RETURNING id',
    [id]
  );
  if (rows.length === 0) {
    return reply.code(404).send({ error: 'Target not found' });
  }
  return { deleted: rows[0].id };
});

const shutdown = async () => {
  try {
    await app.close();
    await pool.end();
  } finally {
    process.exit(0);
  }
};

process.on('SIGTERM', shutdown);
process.on('SIGINT', shutdown);

await app.listen({ host: '0.0.0.0', port: 3000 });
