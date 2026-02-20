ALTER TABLE hosts ADD COLUMN hardening_checks TEXT;
ALTER TABLE hosts ADD COLUMN hardening_checked_at INTEGER;
ALTER TABLE hosts ADD COLUMN hardened_at INTEGER;
ALTER TABLE hosts ADD COLUMN unhardened_at INTEGER;
ALTER TABLE hosts ADD COLUMN auto_hardened_at INTEGER;
ALTER TABLE hosts ADD COLUMN harden_error TEXT;
