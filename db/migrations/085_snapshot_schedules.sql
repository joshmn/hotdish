CREATE TABLE snapshot_schedules (
  vm_id INTEGER PRIMARY KEY REFERENCES vms(id) ON DELETE CASCADE,
  frequency TEXT CHECK (frequency IS NULL OR frequency IN ('off', 'hourly', 'daily', 'weekly')),
  hour INTEGER CHECK (hour IS NULL OR (hour >= 0 AND hour <= 23)),
  minute INTEGER CHECK (minute IS NULL OR (minute >= 0 AND minute <= 59)),
  weekday INTEGER CHECK (weekday IS NULL OR (weekday >= 0 AND weekday <= 6)),
  running_only INTEGER CHECK (running_only IS NULL OR running_only IN (0, 1)),
  keep INTEGER CHECK (keep IS NULL OR keep >= 1),
  max_age_days INTEGER CHECK (max_age_days IS NULL OR max_age_days >= 0),
  max_gb INTEGER CHECK (max_gb IS NULL OR max_gb >= 0),
  updated_at INTEGER NOT NULL DEFAULT (unixepoch())
);

CREATE TABLE snapshot_autos (
  vm_id INTEGER NOT NULL REFERENCES vms(id) ON DELETE CASCADE,
  snapshot TEXT NOT NULL,
  created_at INTEGER NOT NULL DEFAULT (unixepoch()),
  PRIMARY KEY (vm_id, snapshot)
);

CREATE TABLE snapshot_runs (
  id INTEGER PRIMARY KEY,
  vm_id INTEGER NOT NULL REFERENCES vms(id) ON DELETE CASCADE,
  slot_at INTEGER NOT NULL,
  started_at INTEGER NOT NULL,
  finished_at INTEGER,
  status TEXT NOT NULL CHECK (status IN ('running', 'succeeded', 'failed', 'skipped')),
  final INTEGER NOT NULL DEFAULT 0,
  snapshot TEXT,
  reason TEXT,
  job_id INTEGER
);

CREATE INDEX snapshot_runs_vm ON snapshot_runs (vm_id, started_at);

INSERT OR IGNORE INTO alert_rules (key, name, threshold, duration_seconds) VALUES
  ('snapshot_space', 'Snapshots over their space limit', NULL, 0),
  ('snapshot_disk_low', 'Automatic snapshots paused, host disk low', NULL, 0);
