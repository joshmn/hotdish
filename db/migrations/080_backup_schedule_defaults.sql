ALTER TABLE backup_schedules ADD COLUMN keep_monthly INTEGER NOT NULL DEFAULT 0 CHECK (keep_monthly BETWEEN 0 AND 240);
ALTER TABLE backup_schedules ADD COLUMN max_age_days INTEGER CHECK (max_age_days IS NULL OR max_age_days BETWEEN 1 AND 3650);
ALTER TABLE backup_schedules ADD COLUMN max_size_gb INTEGER CHECK (max_size_gb IS NULL OR max_size_gb BETWEEN 1 AND 1000000);
ALTER TABLE backup_schedules ADD COLUMN custom_timing INTEGER NOT NULL DEFAULT 0;
ALTER TABLE backup_schedules ADD COLUMN custom_retention INTEGER NOT NULL DEFAULT 0;
ALTER TABLE backup_schedules ADD COLUMN custom_size INTEGER NOT NULL DEFAULT 0;
UPDATE backup_schedules SET
  custom_timing = CASE WHEN frequency = 'daily' AND hour = 3 THEN 0 ELSE 1 END,
  custom_retention = CASE WHEN keep_daily = 7 AND keep_weekly = 4 THEN 0 ELSE 1 END;
INSERT OR IGNORE INTO alert_rules (key, name, threshold, duration_seconds) VALUES
  ('backup_size_limit', 'VM backups over their size limit', NULL, 0),
  ('backup_storage_warning', 'Backups past the storage warning', NULL, 0);
