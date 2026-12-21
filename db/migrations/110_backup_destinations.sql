CREATE TABLE backup_destinations (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  name TEXT NOT NULL UNIQUE COLLATE NOCASE,
  kind TEXT NOT NULL CHECK (kind IN ('s3', 'sftp', 'rsync.net')),
  config TEXT,
  transfer TEXT NOT NULL DEFAULT '{}',
  use_by_default INTEGER NOT NULL DEFAULT 0
);
INSERT INTO backup_destinations (id, name, kind, use_by_default) VALUES (0, 'S3 backups', 's3', 1);

CREATE TABLE vm_backup_destinations (
  vm_id INTEGER NOT NULL REFERENCES vms(id) ON DELETE CASCADE,
  destination_id INTEGER NOT NULL REFERENCES backup_destinations(id),
  PRIMARY KEY (vm_id, destination_id)
);

CREATE TABLE backup_copies (
  backup_id INTEGER NOT NULL REFERENCES backups(id) ON DELETE CASCADE,
  destination_id INTEGER NOT NULL REFERENCES backup_destinations(id),
  status TEXT NOT NULL CHECK (status IN ('running','succeeded','failed','pruned')),
  PRIMARY KEY (backup_id, destination_id)
);
