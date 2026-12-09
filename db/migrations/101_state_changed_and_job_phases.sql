ALTER TABLE vms ADD COLUMN state_changed_at INTEGER;

CREATE TABLE job_phases (
  job_id INTEGER NOT NULL REFERENCES jobs(id) ON DELETE CASCADE,
  phase TEXT NOT NULL,
  at INTEGER NOT NULL
);

CREATE INDEX job_phases_job ON job_phases (job_id, at);
