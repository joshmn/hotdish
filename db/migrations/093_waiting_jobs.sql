CREATE TEMP TABLE keep_backup_jobs AS SELECT id, job_id FROM backups WHERE job_id IS NOT NULL;
CREATE TEMP TABLE keep_drill_jobs AS SELECT id, job_id FROM drills WHERE job_id IS NOT NULL;

CREATE TABLE jobs_new (
  id INTEGER PRIMARY KEY,
  host_id INTEGER NOT NULL REFERENCES hosts(id),
  vm_id INTEGER REFERENCES vms(id) ON DELETE SET NULL,
  vm_name TEXT,
  kind TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'queued' CHECK (status IN ('queued', 'waiting', 'running', 'succeeded', 'failed', 'cancelled')),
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
  created_at INTEGER NOT NULL DEFAULT (unixepoch()),
  started_at INTEGER,
  finished_at INTEGER,
  remote_call_id TEXT,
  remote_method TEXT,
  source_ip TEXT,
  token_name TEXT,
  subject_type TEXT,
  subject_id INTEGER,
  subject_label TEXT
);

INSERT INTO jobs_new (id, host_id, vm_id, vm_name, kind, status, phase, percent, bytes_done, bytes_total, rate, eta_seconds, params, error, log, command_id, actor, created_at, started_at, finished_at, remote_call_id, remote_method, source_ip, token_name, subject_type, subject_id, subject_label)
  SELECT id, host_id, vm_id, vm_name, kind, status, phase, percent, bytes_done, bytes_total, rate, eta_seconds, params, error, log, command_id, actor, created_at, started_at, finished_at, remote_call_id, remote_method, source_ip, token_name, subject_type, subject_id, subject_label FROM jobs;

DROP TRIGGER IF EXISTS jobs_subject_vm_gone;
DROP TRIGGER IF EXISTS jobs_subject_host_gone;
DROP TRIGGER IF EXISTS jobs_subject_backup_gone;
DROP TRIGGER IF EXISTS jobs_subject_private_network_gone;
DROP TRIGGER IF EXISTS jobs_subject_firewall_gone;
DROP TRIGGER IF EXISTS jobs_subject_image_gone;
DROP TRIGGER IF EXISTS jobs_subject_host_install_gone;
DROP TRIGGER IF EXISTS jobs_subject_iso_gone;

DROP TABLE jobs;
ALTER TABLE jobs_new RENAME TO jobs;

CREATE INDEX jobs_vm ON jobs (vm_id, created_at);
CREATE INDEX jobs_status ON jobs (status);
CREATE INDEX jobs_subject ON jobs (subject_type, subject_id, created_at);

CREATE TRIGGER jobs_subject_vm_gone AFTER DELETE ON vms
BEGIN
  UPDATE jobs SET subject_id = NULL WHERE subject_type = 'vm' AND subject_id = OLD.id;
END;

CREATE TRIGGER jobs_subject_host_gone AFTER DELETE ON hosts
BEGIN
  UPDATE jobs SET subject_id = NULL WHERE subject_type = 'host' AND subject_id = OLD.id;
END;

CREATE TRIGGER jobs_subject_backup_gone AFTER DELETE ON backups
BEGIN
  UPDATE jobs SET subject_id = NULL WHERE subject_type = 'backup' AND subject_id = OLD.id;
END;

CREATE TRIGGER jobs_subject_private_network_gone AFTER DELETE ON private_networks
BEGIN
  UPDATE jobs SET subject_id = NULL WHERE subject_type = 'private_network' AND subject_id = OLD.id;
END;

CREATE TRIGGER jobs_subject_firewall_gone AFTER DELETE ON firewalls
BEGIN
  UPDATE jobs SET subject_id = NULL WHERE subject_type = 'firewall' AND subject_id = OLD.id;
END;

CREATE TRIGGER jobs_subject_image_gone AFTER DELETE ON images
BEGIN
  UPDATE jobs SET subject_id = NULL WHERE subject_type = 'image' AND subject_id = OLD.id;
END;

CREATE TRIGGER jobs_subject_host_install_gone AFTER DELETE ON host_installs
BEGIN
  UPDATE jobs SET subject_id = NULL WHERE subject_type = 'host_install' AND subject_id = OLD.id;
END;

CREATE TRIGGER jobs_subject_iso_gone AFTER DELETE ON isos
BEGIN
  UPDATE jobs SET subject_id = NULL WHERE subject_type = 'iso' AND subject_id = OLD.id;
END;

UPDATE backups SET job_id = (SELECT k.job_id FROM keep_backup_jobs k WHERE k.id = backups.id) WHERE id IN (SELECT id FROM keep_backup_jobs);
UPDATE drills SET job_id = (SELECT k.job_id FROM keep_drill_jobs k WHERE k.id = drills.id) WHERE id IN (SELECT id FROM keep_drill_jobs);
DROP TABLE keep_backup_jobs;
DROP TABLE keep_drill_jobs;

CREATE TABLE job_slots (
  job_id INTEGER NOT NULL REFERENCES jobs(id) ON DELETE CASCADE,
  host_id INTEGER NOT NULL,
  PRIMARY KEY (job_id, host_id)
);
CREATE INDEX job_slots_host ON job_slots (host_id, job_id);
