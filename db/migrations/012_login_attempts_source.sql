CREATE INDEX IF NOT EXISTS login_attempts_source ON login_attempts (source_ip, created_at);
