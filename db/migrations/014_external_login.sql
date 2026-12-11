ALTER TABLE sessions ADD COLUMN external_provider TEXT;
ALTER TABLE sessions ADD COLUMN external_identity TEXT;
ALTER TABLE sessions ADD COLUMN external_binding TEXT;

CREATE TABLE oidc_login_attempts (
  state_hash TEXT PRIMARY KEY,
  browser_hash TEXT NOT NULL,
  nonce TEXT NOT NULL,
  verifier TEXT NOT NULL,
  configuration_hash TEXT NOT NULL,
  expires_at INTEGER NOT NULL
);
CREATE INDEX oidc_login_attempts_expiry ON oidc_login_attempts(expires_at);
