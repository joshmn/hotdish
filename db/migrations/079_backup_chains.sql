ALTER TABLE backups ADD COLUMN parent_id INTEGER REFERENCES backups(id) ON DELETE SET NULL;
ALTER TABLE backups ADD COLUMN incremental INTEGER NOT NULL DEFAULT 0;
ALTER TABLE backups ADD COLUMN checkpoint TEXT;
CREATE INDEX backups_parent ON backups (parent_id) WHERE parent_id IS NOT NULL;
ALTER TABLE backup_schedules ADD COLUMN full_every_days INTEGER CHECK (full_every_days IS NULL OR full_every_days BETWEEN 0 AND 90);
CREATE TABLE backup_chain_resets (
  vm_id INTEGER PRIMARY KEY REFERENCES vms(id) ON DELETE CASCADE,
  reason TEXT NOT NULL,
  reset_at INTEGER NOT NULL
);
