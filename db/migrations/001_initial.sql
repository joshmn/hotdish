CREATE TABLE hosts (
  id INTEGER PRIMARY KEY,
  name TEXT NOT NULL UNIQUE,
  kind TEXT NOT NULL CHECK (kind IN ('local', 'remote')),
  cert_fingerprint TEXT,
  agent_version TEXT,
  status TEXT NOT NULL DEFAULT 'offline' CHECK (status IN ('online', 'offline', 'catching_up')),
  last_seen_at INTEGER,
  last_acked_seq INTEGER NOT NULL DEFAULT 0,
  bridge TEXT,
  created_at INTEGER NOT NULL DEFAULT (CAST(strftime('%s', 'now') AS INTEGER))
);

CREATE TABLE enrollment_tokens (
  id INTEGER PRIMARY KEY,
  host_name TEXT NOT NULL,
  token_hash TEXT NOT NULL UNIQUE,
  expires_at INTEGER NOT NULL,
  used_at INTEGER,
  created_at INTEGER NOT NULL DEFAULT (CAST(strftime('%s', 'now') AS INTEGER))
);

CREATE TABLE users (
  id INTEGER PRIMARY KEY,
  username TEXT NOT NULL UNIQUE,
  password_hash TEXT NOT NULL,
  totp_secret TEXT,
  totp_enabled INTEGER NOT NULL DEFAULT 0,
  created_at INTEGER NOT NULL DEFAULT (CAST(strftime('%s', 'now') AS INTEGER)),
  updated_at INTEGER NOT NULL DEFAULT (CAST(strftime('%s', 'now') AS INTEGER))
);

CREATE TABLE recovery_codes (
  id INTEGER PRIMARY KEY,
  user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  code_hash TEXT NOT NULL,
  used_at INTEGER
);

CREATE TABLE sessions (
  id INTEGER PRIMARY KEY,
  token_hash TEXT NOT NULL UNIQUE,
  user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  csrf_token TEXT NOT NULL,
  totp_verified INTEGER NOT NULL DEFAULT 0,
  source_ip TEXT,
  user_agent TEXT,
  created_at INTEGER NOT NULL DEFAULT (CAST(strftime('%s', 'now') AS INTEGER)),
  last_seen_at INTEGER NOT NULL DEFAULT (CAST(strftime('%s', 'now') AS INTEGER)),
  expires_at INTEGER NOT NULL
);

CREATE TABLE login_attempts (
  id INTEGER PRIMARY KEY,
  username TEXT NOT NULL,
  source_ip TEXT,
  success INTEGER NOT NULL,
  created_at INTEGER NOT NULL DEFAULT (CAST(strftime('%s', 'now') AS INTEGER))
);
CREATE INDEX login_attempts_recent ON login_attempts (username, created_at);

CREATE TABLE api_tokens (
  id INTEGER PRIMARY KEY,
  name TEXT NOT NULL,
  token_hash TEXT NOT NULL UNIQUE,
  scope TEXT NOT NULL CHECK (scope IN ('read', 'full')),
  last_used_at INTEGER,
  revoked_at INTEGER,
  created_at INTEGER NOT NULL DEFAULT (CAST(strftime('%s', 'now') AS INTEGER))
);

CREATE TABLE settings (
  key TEXT PRIMARY KEY,
  value TEXT NOT NULL,
  encrypted INTEGER NOT NULL DEFAULT 0,
  updated_at INTEGER NOT NULL DEFAULT (CAST(strftime('%s', 'now') AS INTEGER))
);

CREATE TABLE ssh_keys (
  id INTEGER PRIMARY KEY,
  name TEXT NOT NULL,
  public_key TEXT NOT NULL,
  fingerprint TEXT NOT NULL UNIQUE,
  created_at INTEGER NOT NULL DEFAULT (CAST(strftime('%s', 'now') AS INTEGER))
);

CREATE TABLE images (
  id INTEGER PRIMARY KEY,
  name TEXT NOT NULL UNIQUE,
  arch TEXT NOT NULL CHECK (arch IN ('amd64', 'arm64')),
  family TEXT NOT NULL,
  version TEXT NOT NULL,
  osinfo TEXT NOT NULL,
  source_url TEXT NOT NULL,
  checksum_url TEXT NOT NULL,
  local_path TEXT NOT NULL,
  sha256 TEXT,
  default_username TEXT NOT NULL,
  guest_agent_package TEXT NOT NULL,
  enabled INTEGER NOT NULL DEFAULT 1,
  refreshed_at INTEGER,
  created_at INTEGER NOT NULL DEFAULT (CAST(strftime('%s', 'now') AS INTEGER))
);

CREATE TABLE scripts (
  id INTEGER PRIMARY KEY,
  name TEXT NOT NULL UNIQUE,
  body TEXT NOT NULL,
  builtin INTEGER NOT NULL DEFAULT 0,
  created_at INTEGER NOT NULL DEFAULT (CAST(strftime('%s', 'now') AS INTEGER)),
  updated_at INTEGER NOT NULL DEFAULT (CAST(strftime('%s', 'now') AS INTEGER))
);

CREATE TABLE subnets (
  id INTEGER PRIMARY KEY,
  host_id INTEGER NOT NULL REFERENCES hosts(id),
  cidr TEXT NOT NULL,
  gateway TEXT NOT NULL,
  dns TEXT NOT NULL,
  excluded TEXT NOT NULL DEFAULT '[]',
  created_at INTEGER NOT NULL DEFAULT (CAST(strftime('%s', 'now') AS INTEGER)),
  UNIQUE (host_id, cidr)
);

CREATE TABLE vms (
  id INTEGER PRIMARY KEY,
  host_id INTEGER NOT NULL REFERENCES hosts(id),
  name TEXT NOT NULL,
  uuid TEXT,
  mac TEXT NOT NULL UNIQUE,
  image_id INTEGER NOT NULL REFERENCES images(id),
  script_id INTEGER REFERENCES scripts(id) ON DELETE SET NULL,
  baseline INTEGER NOT NULL DEFAULT 1,
  protected INTEGER NOT NULL DEFAULT 1,
  vcpus INTEGER NOT NULL,
  ram_mb INTEGER NOT NULL,
  disk_gb INTEGER NOT NULL,
  desired_state TEXT NOT NULL DEFAULT 'running' CHECK (desired_state IN ('running', 'stopped')),
  status TEXT NOT NULL DEFAULT 'provisioning' CHECK (status IN ('provisioning', 'ready', 'failed', 'deleting')),
  tailscale_ip TEXT,
  tailscale_device_id TEXT,
  notes TEXT NOT NULL DEFAULT '',
  created_at INTEGER NOT NULL DEFAULT (CAST(strftime('%s', 'now') AS INTEGER)),
  updated_at INTEGER NOT NULL DEFAULT (CAST(strftime('%s', 'now') AS INTEGER)),
  UNIQUE (host_id, name)
);

CREATE TABLE ips (
  id INTEGER PRIMARY KEY,
  subnet_id INTEGER NOT NULL REFERENCES subnets(id) ON DELETE CASCADE,
  address TEXT NOT NULL,
  position INTEGER NOT NULL,
  state TEXT NOT NULL DEFAULT 'free' CHECK (state IN ('free', 'reserved', 'used', 'excluded')),
  vm_id INTEGER REFERENCES vms(id) ON DELETE SET NULL,
  updated_at INTEGER NOT NULL DEFAULT (CAST(strftime('%s', 'now') AS INTEGER)),
  UNIQUE (subnet_id, address)
);
CREATE INDEX ips_free ON ips (subnet_id, state, position);
CREATE INDEX ips_vm ON ips (vm_id);

CREATE TABLE jobs (
  id INTEGER PRIMARY KEY,
  host_id INTEGER NOT NULL REFERENCES hosts(id),
  vm_id INTEGER REFERENCES vms(id) ON DELETE SET NULL,
  vm_name TEXT,
  kind TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'queued' CHECK (status IN ('queued', 'running', 'succeeded', 'failed', 'cancelled')),
  phase TEXT,
  percent REAL,
  bytes_done INTEGER,
  bytes_total INTEGER,
  rate INTEGER,
  eta_seconds INTEGER,
  params TEXT NOT NULL DEFAULT '{}',
  error TEXT,
  log TEXT NOT NULL DEFAULT '',
  command_id TEXT UNIQUE,
  actor TEXT NOT NULL,
  created_at INTEGER NOT NULL DEFAULT (CAST(strftime('%s', 'now') AS INTEGER)),
  started_at INTEGER,
  finished_at INTEGER
);
CREATE INDEX jobs_vm ON jobs (vm_id, created_at);
CREATE INDEX jobs_status ON jobs (status);

CREATE TABLE backup_schedules (
  id INTEGER PRIMARY KEY,
  vm_id INTEGER NOT NULL UNIQUE REFERENCES vms(id) ON DELETE CASCADE,
  frequency TEXT NOT NULL DEFAULT 'daily' CHECK (frequency IN ('daily', 'weekly', 'off')),
  hour INTEGER NOT NULL DEFAULT 3 CHECK (hour BETWEEN 0 AND 23),
  weekday INTEGER NOT NULL DEFAULT 0 CHECK (weekday BETWEEN 0 AND 6),
  keep_daily INTEGER NOT NULL DEFAULT 7,
  keep_weekly INTEGER NOT NULL DEFAULT 4,
  drill_interval_days INTEGER NOT NULL DEFAULT 30,
  updated_at INTEGER NOT NULL DEFAULT (CAST(strftime('%s', 'now') AS INTEGER))
);

CREATE TABLE backups (
  id INTEGER PRIMARY KEY,
  host_id INTEGER NOT NULL REFERENCES hosts(id),
  vm_id INTEGER REFERENCES vms(id) ON DELETE SET NULL,
  vm_name TEXT NOT NULL,
  kind TEXT NOT NULL CHECK (kind IN ('scheduled', 'manual', 'database')),
  object_prefix TEXT NOT NULL,
  status TEXT NOT NULL CHECK (status IN ('running', 'succeeded', 'failed', 'cancelled', 'pruned')),
  size_bytes INTEGER,
  sha256 TEXT,
  duration_ms INTEGER,
  manifest TEXT,
  error TEXT,
  job_id INTEGER REFERENCES jobs(id) ON DELETE SET NULL,
  started_at INTEGER NOT NULL DEFAULT (CAST(strftime('%s', 'now') AS INTEGER)),
  finished_at INTEGER
);
CREATE INDEX backups_vm ON backups (vm_id, started_at);

CREATE TABLE drills (
  id INTEGER PRIMARY KEY,
  vm_id INTEGER REFERENCES vms(id) ON DELETE CASCADE,
  backup_id INTEGER REFERENCES backups(id) ON DELETE SET NULL,
  status TEXT NOT NULL CHECK (status IN ('running', 'passed', 'failed', 'skipped')),
  error TEXT,
  duration_ms INTEGER,
  job_id INTEGER REFERENCES jobs(id) ON DELETE SET NULL,
  started_at INTEGER NOT NULL DEFAULT (CAST(strftime('%s', 'now') AS INTEGER)),
  finished_at INTEGER
);

CREATE TABLE metrics_1m (
  host_id INTEGER NOT NULL,
  subject TEXT NOT NULL,
  metric TEXT NOT NULL,
  ts INTEGER NOT NULL,
  avg REAL NOT NULL,
  max REAL NOT NULL,
  PRIMARY KEY (host_id, subject, metric, ts)
) WITHOUT ROWID;

CREATE TABLE metrics_1h (
  host_id INTEGER NOT NULL,
  subject TEXT NOT NULL,
  metric TEXT NOT NULL,
  ts INTEGER NOT NULL,
  avg REAL NOT NULL,
  max REAL NOT NULL,
  PRIMARY KEY (host_id, subject, metric, ts)
) WITHOUT ROWID;

CREATE TABLE checks (
  id INTEGER PRIMARY KEY,
  vm_id INTEGER NOT NULL REFERENCES vms(id) ON DELETE CASCADE,
  kind TEXT NOT NULL CHECK (kind IN ('http', 'tcp')),
  target TEXT NOT NULL,
  expected_status INTEGER,
  interval_seconds INTEGER NOT NULL DEFAULT 60,
  enabled INTEGER NOT NULL DEFAULT 1,
  last_ok INTEGER,
  last_error TEXT,
  last_checked_at INTEGER,
  consecutive_failures INTEGER NOT NULL DEFAULT 0,
  created_at INTEGER NOT NULL DEFAULT (CAST(strftime('%s', 'now') AS INTEGER))
);

CREATE TABLE alert_rules (
  id INTEGER PRIMARY KEY,
  key TEXT NOT NULL UNIQUE,
  name TEXT NOT NULL,
  threshold REAL,
  duration_seconds INTEGER NOT NULL DEFAULT 0,
  enabled INTEGER NOT NULL DEFAULT 1,
  updated_at INTEGER NOT NULL DEFAULT (CAST(strftime('%s', 'now') AS INTEGER))
);

CREATE TABLE alert_channels (
  id INTEGER PRIMARY KEY,
  name TEXT NOT NULL,
  kind TEXT NOT NULL CHECK (kind IN ('email', 'webhook')),
  format TEXT NOT NULL CHECK (format IN ('email', 'slack', 'discord', 'ntfy', 'generic')),
  target TEXT NOT NULL,
  enabled INTEGER NOT NULL DEFAULT 1,
  created_at INTEGER NOT NULL DEFAULT (CAST(strftime('%s', 'now') AS INTEGER))
);

CREATE TABLE alerts (
  id INTEGER PRIMARY KEY,
  rule_key TEXT NOT NULL,
  host_id INTEGER REFERENCES hosts(id),
  subject TEXT NOT NULL,
  fingerprint TEXT NOT NULL,
  status TEXT NOT NULL CHECK (status IN ('firing', 'resolved')),
  message TEXT NOT NULL,
  acknowledged_at INTEGER,
  acknowledged_by TEXT,
  started_at INTEGER NOT NULL DEFAULT (CAST(strftime('%s', 'now') AS INTEGER)),
  resolved_at INTEGER,
  last_notified_at INTEGER
);
CREATE UNIQUE INDEX alerts_one_firing ON alerts (fingerprint) WHERE status = 'firing';

CREATE TABLE terminal_sessions (
  id INTEGER PRIMARY KEY,
  vm_name TEXT NOT NULL,
  actor TEXT NOT NULL,
  mode TEXT NOT NULL CHECK (mode IN ('ssh', 'serial', 'vnc')),
  recording_path TEXT,
  started_at INTEGER NOT NULL DEFAULT (CAST(strftime('%s', 'now') AS INTEGER)),
  ended_at INTEGER
);

CREATE TABLE audit_log (
  id INTEGER PRIMARY KEY,
  ts INTEGER NOT NULL,
  actor TEXT NOT NULL,
  token_name TEXT,
  source_ip TEXT,
  action TEXT NOT NULL,
  target TEXT,
  details TEXT NOT NULL DEFAULT '{}',
  result TEXT NOT NULL CHECK (result IN ('ok', 'failed')),
  prev_hash TEXT NOT NULL,
  hash TEXT NOT NULL
);
CREATE INDEX audit_log_ts ON audit_log (ts);
CREATE INDEX audit_log_target ON audit_log (target, ts);

CREATE TRIGGER audit_log_no_update BEFORE UPDATE ON audit_log
BEGIN
  SELECT RAISE(ABORT, 'audit_log is append-only');
END;

CREATE TRIGGER audit_log_no_recent_delete BEFORE DELETE ON audit_log
WHEN old.ts > CAST(strftime('%s', 'now') AS INTEGER) - 86400 * COALESCE((SELECT CAST(value AS INTEGER) FROM settings WHERE key = 'audit.retention_days'), 365)
BEGIN
  SELECT RAISE(ABORT, 'audit_log rows inside the retention window cannot be deleted');
END;

INSERT INTO hosts (id, name, kind, status) VALUES (1, 'local', 'local', 'online');

INSERT INTO images (name, arch, family, version, osinfo, source_url, checksum_url, local_path, default_username, guest_agent_package)
VALUES
  ('ubuntu-22.04', 'amd64', 'ubuntu', '22.04', 'ubuntu22.04',
   'https://cloud-images.ubuntu.com/jammy/current/jammy-server-cloudimg-amd64.img',
   'https://cloud-images.ubuntu.com/jammy/current/SHA256SUMS',
   'images/jammy-server-cloudimg-amd64.img', 'ubuntu', 'qemu-guest-agent'),
  ('ubuntu-22.04-arm64', 'arm64', 'ubuntu', '22.04', 'ubuntu22.04',
   'https://cloud-images.ubuntu.com/jammy/current/jammy-server-cloudimg-arm64.img',
   'https://cloud-images.ubuntu.com/jammy/current/SHA256SUMS',
   'images/jammy-server-cloudimg-arm64.img', 'ubuntu', 'qemu-guest-agent');

INSERT INTO alert_rules (key, name, threshold, duration_seconds) VALUES
  ('host_disk', 'Host disk filling up', 85, 0),
  ('host_ram', 'Host RAM usage high', 90, 300),
  ('smart_failure', 'Drive failing its SMART check', NULL, 0),
  ('vm_stopped', 'VM down when it should be running', NULL, 60),
  ('agent_unresponsive', 'Guest agent not answering', NULL, 300),
  ('check_failing', 'Uptime check failing', 3, 0),
  ('backup_failed', 'Backup failed', NULL, 0),
  ('backup_overdue', 'Backup overdue', 24, 0),
  ('ip_pool_low', 'IP pool running out', 2, 0),
  ('drill_failed', 'Restore drill failed', NULL, 0),
  ('drill_overdue', 'Restore drill overdue', 7, 0),
  ('panel_unreachable', 'Panel unreachable', 24, 0),
  ('host_offline', 'Host stopped checking in', 120, 0),
  ('host_drift', 'Host hardening drifted', NULL, 0),
  ('libvirtd_down', 'libvirtd not running', NULL, 0),
  ('mdraid_degraded', 'RAID array degraded', NULL, 0);
