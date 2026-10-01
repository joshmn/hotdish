CREATE TABLE isos (
  id INTEGER PRIMARY KEY,
  host_id INTEGER NOT NULL REFERENCES hosts(id) ON DELETE CASCADE,
  name TEXT NOT NULL,
  size_bytes INTEGER,
  sha256 TEXT,
  source TEXT NOT NULL CHECK (source IN ('url', 'upload', 'found')),
  source_url TEXT,
  status TEXT NOT NULL CHECK (status IN ('downloading', 'uploading', 'ready', 'failed')),
  job_id INTEGER,
  upload_id TEXT,
  error TEXT,
  created_by TEXT NOT NULL DEFAULT '',
  created_at INTEGER NOT NULL DEFAULT (unixepoch()),
  updated_at INTEGER NOT NULL DEFAULT (unixepoch()),
  UNIQUE (host_id, name)
);

CREATE TABLE vm_iso_installs (
  vm_id INTEGER PRIMARY KEY REFERENCES vms(id) ON DELETE CASCADE,
  iso_id INTEGER REFERENCES isos(id) ON DELETE SET NULL,
  iso_name TEXT NOT NULL,
  drivers_iso_id INTEGER REFERENCES isos(id) ON DELETE SET NULL,
  drivers_iso_name TEXT,
  firmware TEXT NOT NULL CHECK (firmware IN ('uefi', 'bios')),
  windows INTEGER NOT NULL DEFAULT 0,
  tpm INTEGER NOT NULL DEFAULT 0,
  osinfo TEXT NOT NULL,
  agent_seen_at INTEGER,
  ejected_at INTEGER,
  created_at INTEGER NOT NULL DEFAULT (unixepoch())
);

ALTER TABLE hosts ADD COLUMN iso_folder TEXT;

INSERT OR IGNORE INTO images (name, arch, family, version, osinfo, source_url, checksum_url, local_path, default_username, guest_agent_package, enabled)
VALUES
  ('iso', 'amd64', 'iso', '', 'generic', '', '', '', '', '', 0),
  ('iso-arm64', 'arm64', 'iso', '', 'generic', '', '', '', '', '', 0);

CREATE TRIGGER jobs_subject_iso_gone AFTER DELETE ON isos
BEGIN
  UPDATE jobs SET subject_id = NULL WHERE subject_type = 'iso' AND subject_id = OLD.id;
END;
