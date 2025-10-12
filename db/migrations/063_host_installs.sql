CREATE TABLE host_installs (
  id INTEGER PRIMARY KEY,
  address TEXT NOT NULL,
  port INTEGER NOT NULL,
  username TEXT NOT NULL,
  name TEXT,
  bridge TEXT,
  create_bridge INTEGER NOT NULL DEFAULT 1,
  auth TEXT NOT NULL CHECK (auth IN ('password', 'key')),
  secret TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'installing' CHECK (status IN ('installing', 'failed')),
  error TEXT,
  job_id INTEGER,
  created_at INTEGER NOT NULL DEFAULT (unixepoch()),
  updated_at INTEGER NOT NULL DEFAULT (unixepoch()),
  UNIQUE (address, port)
);
