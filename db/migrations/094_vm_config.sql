ALTER TABLE vms ADD COLUMN dns TEXT;
ALTER TABLE vms ADD COLUMN autostart INTEGER NOT NULL DEFAULT 1;

CREATE TABLE vm_pending (
  vm_id INTEGER PRIMARY KEY REFERENCES vms(id) ON DELETE CASCADE,
  changes TEXT NOT NULL DEFAULT '[]',
  checked_at INTEGER NOT NULL
);

CREATE TABLE vm_restarts (
  vm_id INTEGER PRIMARY KEY REFERENCES vms(id) ON DELETE CASCADE,
  run_at INTEGER NOT NULL,
  actor TEXT NOT NULL,
  created_at INTEGER NOT NULL DEFAULT (unixepoch()),
  last_error TEXT
);
CREATE INDEX vm_restarts_run_at ON vm_restarts (run_at);
