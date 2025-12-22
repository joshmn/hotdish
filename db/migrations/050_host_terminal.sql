CREATE TABLE terminal_sessions_new (
  id INTEGER PRIMARY KEY,
  vm_name TEXT NOT NULL,
  actor TEXT NOT NULL,
  mode TEXT NOT NULL CHECK (mode IN ('ssh', 'serial', 'vnc', 'host')),
  recording_path TEXT,
  started_at INTEGER NOT NULL DEFAULT (unixepoch()),
  ended_at INTEGER,
  host_id INTEGER
);
INSERT INTO terminal_sessions_new (id, vm_name, actor, mode, recording_path, started_at, ended_at)
  SELECT id, vm_name, actor, mode, recording_path, started_at, ended_at FROM terminal_sessions;
DROP TABLE terminal_sessions;
ALTER TABLE terminal_sessions_new RENAME TO terminal_sessions;
CREATE INDEX terminal_sessions_host ON terminal_sessions (host_id, id) WHERE host_id IS NOT NULL;
