ALTER TABLE hosts ADD COLUMN smart_report TEXT;
ALTER TABLE hosts ADD COLUMN smart_checked_at INTEGER;
ALTER TABLE hosts ADD COLUMN pending_updates TEXT;
ALTER TABLE hosts ADD COLUMN updates_checked_at INTEGER;
ALTER TABLE hosts ADD COLUMN tailscale_ssh_state TEXT;
