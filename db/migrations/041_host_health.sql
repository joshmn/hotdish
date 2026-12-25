CREATE TABLE host_health_schedules (
  host_id INTEGER PRIMARY KEY REFERENCES hosts(id) ON DELETE CASCADE,
  interval_seconds INTEGER NOT NULL CHECK (interval_seconds IN (3600, 21600, 86400)),
  next_at INTEGER NOT NULL
);

CREATE TABLE host_health_checks (
  id INTEGER PRIMARY KEY,
  host_id INTEGER NOT NULL REFERENCES hosts(id) ON DELETE CASCADE,
  checked_at INTEGER NOT NULL,
  actor TEXT,
  status TEXT NOT NULL,
  ram_percent REAL,
  disk_percent REAL,
  report TEXT NOT NULL
);

CREATE INDEX host_health_history ON host_health_checks (host_id, checked_at DESC, id DESC);
CREATE INDEX host_health_retention ON host_health_checks (checked_at);
