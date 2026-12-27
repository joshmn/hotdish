CREATE TABLE metric_sources (
  source TEXT PRIMARY KEY,
  vm_id INTEGER UNIQUE REFERENCES vms(id) ON DELETE CASCADE,
  host_id INTEGER UNIQUE REFERENCES hosts(id) ON DELETE CASCADE,
  series_limit INTEGER NOT NULL DEFAULT 64,
  rpm INTEGER NOT NULL DEFAULT 60,
  kib INTEGER NOT NULL DEFAULT 16,
  days INTEGER NOT NULL DEFAULT 90,
  CHECK (source = 'fleet/0' OR vm_id IS NOT NULL OR host_id IS NOT NULL)
);

INSERT INTO metric_sources(source) VALUES ('fleet/0');

CREATE TABLE metric_keys (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  source TEXT NOT NULL REFERENCES metric_sources(source) ON DELETE CASCADE,
  name TEXT NOT NULL,
  digest TEXT NOT NULL UNIQUE,
  created_at INTEGER NOT NULL,
  last_used_at INTEGER,
  revoked_at INTEGER
);
CREATE UNIQUE INDEX metric_key_names ON metric_keys(source, lower(name)) WHERE revoked_at IS NULL;

CREATE TABLE metric_reports (
  id INTEGER PRIMARY KEY,
  source TEXT NOT NULL REFERENCES metric_sources(source) ON DELETE CASCADE,
  key_id INTEGER NOT NULL REFERENCES metric_keys(id) ON DELETE CASCADE,
  ts INTEGER NOT NULL,
  status INTEGER NOT NULL,
  via TEXT NOT NULL,
  message TEXT NOT NULL
);
CREATE INDEX metric_reports_recent ON metric_reports(source, ts);

CREATE TABLE metric_streams (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  source TEXT NOT NULL REFERENCES metric_sources(source) ON DELETE CASCADE,
  name TEXT NOT NULL,
  label TEXT NOT NULL,
  kind TEXT NOT NULL,
  unit TEXT NOT NULL,
  precision INTEGER NOT NULL DEFAULT 2,
  interval INTEGER NOT NULL DEFAULT 60,
  blocked INTEGER NOT NULL DEFAULT 0,
  UNIQUE(source, name)
);

CREATE TABLE metric_samples (
  stream_id INTEGER NOT NULL REFERENCES metric_streams(id) ON DELETE CASCADE,
  ts INTEGER NOT NULL,
  value REAL NOT NULL,
  PRIMARY KEY(stream_id, ts)
) WITHOUT ROWID;

CREATE TABLE metric_charts (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  source TEXT NOT NULL REFERENCES metric_sources(source) ON DELETE CASCADE,
  config TEXT NOT NULL
);
CREATE INDEX metric_charts_source ON metric_charts(source);

CREATE TABLE metric_alerts (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  stream_id INTEGER NOT NULL REFERENCES metric_streams(id) ON DELETE CASCADE,
  condition TEXT NOT NULL,
  threshold REAL NOT NULL,
  duration INTEGER NOT NULL,
  enabled INTEGER NOT NULL DEFAULT 1
);
