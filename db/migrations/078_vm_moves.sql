CREATE TABLE vm_moves (
  id INTEGER PRIMARY KEY,
  vm_id INTEGER NOT NULL REFERENCES vms(id) ON DELETE CASCADE,
  vm_name TEXT NOT NULL,
  job_id INTEGER,
  source_host_id INTEGER NOT NULL,
  target_host_id INTEGER NOT NULL,
  address_id INTEGER,
  state TEXT NOT NULL DEFAULT 'running' CHECK (state IN ('running', 'switched', 'done', 'failed')),
  was_running INTEGER NOT NULL DEFAULT 0,
  started_on_target INTEGER NOT NULL DEFAULT 0,
  error TEXT,
  created_at INTEGER NOT NULL DEFAULT (unixepoch()),
  finished_at INTEGER
);

CREATE INDEX vm_moves_vm ON vm_moves (vm_id, state);
CREATE INDEX vm_moves_target ON vm_moves (target_host_id, state);
