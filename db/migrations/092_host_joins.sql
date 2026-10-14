CREATE TABLE host_joins (
  id INTEGER PRIMARY KEY,
  token_hash TEXT NOT NULL UNIQUE,
  name TEXT,
  tailscale INTEGER NOT NULL DEFAULT 1,
  create_bridge INTEGER NOT NULL DEFAULT 1,
  agent_url TEXT NOT NULL,
  base_url TEXT NOT NULL,
  trusted INTEGER NOT NULL DEFAULT 0,
  status TEXT NOT NULL DEFAULT 'waiting' CHECK (status IN ('waiting', 'running', 'connected', 'failed')),
  step TEXT,
  error TEXT,
  source_ip TEXT,
  arch TEXT,
  job_id INTEGER,
  created_by TEXT NOT NULL,
  expires_at INTEGER NOT NULL,
  created_at INTEGER NOT NULL DEFAULT (unixepoch()),
  updated_at INTEGER NOT NULL DEFAULT (unixepoch())
);

CREATE INDEX host_joins_expiry ON host_joins (expires_at);
