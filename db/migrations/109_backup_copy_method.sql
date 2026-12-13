ALTER TABLE backup_schedules ADD COLUMN copy_method TEXT CHECK (copy_method IS NULL OR copy_method IN ('host', 'stream'));
