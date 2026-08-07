ALTER TABLE vms ADD COLUMN last_crash_at INTEGER;
ALTER TABLE vms ADD COLUMN last_crash_kind TEXT;
INSERT OR IGNORE INTO alert_rules (key, name, threshold, duration_seconds) VALUES ('vm_crashed', 'VM crashed or its watchdog restarted it', NULL, 0);
