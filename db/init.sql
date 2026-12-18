CREATE TABLE targets (
  id SERIAL PRIMARY KEY,
  name TEXT NOT NULL,
  health_url TEXT NOT NULL,
  enabled BOOLEAN NOT NULL DEFAULT true
);

CREATE TABLE checks (
  id BIGSERIAL PRIMARY KEY,
  target_id INT NOT NULL REFERENCES targets(id) ON DELETE CASCADE,
  checked_at TIMESTAMPTZ NOT NULL,
  ok BOOLEAN NOT NULL,
  http_status INT,
  latency_ms INT,
  error TEXT,
  served_by TEXT
);

CREATE INDEX ON checks (target_id, checked_at);

CREATE TABLE settings (
  key TEXT PRIMARY KEY,
  value JSONB NOT NULL
);

INSERT INTO targets (name, health_url)
VALUES ('service', 'http://nginx/health');

INSERT INTO settings (key, value) VALUES
  ('interval_seconds', '60'::jsonb),
  ('timeout_ms', '5000'::jsonb),
  ('retention_days', '90'::jsonb),
  ('failure_threshold', '1'::jsonb);
