CREATE TABLE vm_disks (
  id INTEGER PRIMARY KEY,
  vm_id INTEGER NOT NULL REFERENCES vms(id) ON DELETE CASCADE,
  name TEXT NOT NULL,
  target TEXT NOT NULL,
  size_gb INTEGER NOT NULL CHECK (size_gb > 0),
  formatted INTEGER NOT NULL DEFAULT 0,
  pending_start INTEGER NOT NULL DEFAULT 0,
  created_at INTEGER NOT NULL DEFAULT (unixepoch()),
  updated_at INTEGER NOT NULL DEFAULT (unixepoch()),
  UNIQUE (vm_id, name),
  UNIQUE (vm_id, target)
);

CREATE INDEX vm_disks_vm ON vm_disks (vm_id);
