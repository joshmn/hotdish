CREATE TABLE vm_integrations (
  vm_id INTEGER NOT NULL REFERENCES vms(id) ON DELETE CASCADE,
  integration TEXT NOT NULL,
  installed_at INTEGER NOT NULL,
  version TEXT NOT NULL,
  fingerprint TEXT NOT NULL,
  PRIMARY KEY (vm_id, integration)
);
