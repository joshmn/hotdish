CREATE TABLE job_lines (
  id INTEGER PRIMARY KEY,
  job_id INTEGER NOT NULL REFERENCES jobs(id) ON DELETE CASCADE,
  at_ms INTEGER NOT NULL,
  host_id INTEGER,
  source TEXT,
  ref TEXT,
  seq INTEGER,
  line TEXT NOT NULL
);

CREATE INDEX job_lines_job ON job_lines (job_id, at_ms, id);

CREATE UNIQUE INDEX job_lines_seq ON job_lines (job_id, ref, seq);
