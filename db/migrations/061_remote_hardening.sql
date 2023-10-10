ALTER TABLE hosts ADD COLUMN s3_access_key TEXT;
ALTER TABLE hosts ADD COLUMN s3_secret_key TEXT;
ALTER TABLE hosts ADD COLUMN s3_prefix TEXT;
ALTER TABLE hosts ADD COLUMN outdated INTEGER NOT NULL DEFAULT 0;
ALTER TABLE hosts ADD COLUMN agent_epoch TEXT;
ALTER TABLE hosts ADD COLUMN cert_fingerprint_previous TEXT;

CREATE TABLE remote_applied_events (
  host_id INTEGER NOT NULL,
  seq INTEGER NOT NULL,
  applied_at INTEGER NOT NULL DEFAULT (CAST(strftime('%s', 'now') AS INTEGER)),
  PRIMARY KEY (host_id, seq)
) WITHOUT ROWID;
CREATE INDEX remote_applied_events_age ON remote_applied_events (applied_at);
