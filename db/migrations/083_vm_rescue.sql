CREATE TABLE vm_rescues (
  vm_id INTEGER PRIMARY KEY REFERENCES vms(id) ON DELETE CASCADE,
  phase TEXT NOT NULL DEFAULT 'entering',
  password TEXT NOT NULL,
  domain_xml TEXT,
  was_running INTEGER NOT NULL DEFAULT 0,
  error TEXT,
  started_by TEXT NOT NULL,
  started_at INTEGER NOT NULL DEFAULT (unixepoch()),
  updated_at INTEGER NOT NULL DEFAULT (unixepoch())
);
