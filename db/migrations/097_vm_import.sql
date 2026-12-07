ALTER TABLE vms ADD COLUMN origin TEXT NOT NULL DEFAULT 'built' CHECK (origin IN ('built', 'adopted', 'imported'));
ALTER TABLE vms ADD COLUMN import_report TEXT;
ALTER TABLE vms ADD COLUMN import_fallback TEXT;
UPDATE vms SET origin = 'adopted' WHERE disk_gb = 0 AND created_with IS NULL;

CREATE TABLE ignored_domains (
  id INTEGER PRIMARY KEY,
  host_id INTEGER NOT NULL REFERENCES hosts(id) ON DELETE CASCADE,
  uuid TEXT NOT NULL,
  name TEXT NOT NULL,
  ignored_by TEXT NOT NULL,
  created_at INTEGER NOT NULL DEFAULT (unixepoch()),
  UNIQUE (host_id, uuid)
);
