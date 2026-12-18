import Fastify from 'fastify';
import pg from 'pg';

const { Pool } = pg;

const serverName = process.env.SERVER_NAME;
const databaseUrl = process.env.DATABASE_URL;

if (!serverName) {
  throw new Error('SERVER_NAME environment variable is required');
}
if (!databaseUrl) {
  throw new Error('DATABASE_URL environment variable is required');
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
