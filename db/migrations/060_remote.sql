ALTER TABLE hosts ADD COLUMN behind_events INTEGER NOT NULL DEFAULT 0;
ALTER TABLE hosts ADD COLUMN arch TEXT;
CREATE INDEX enrollment_tokens_expiry ON enrollment_tokens (expires_at);
