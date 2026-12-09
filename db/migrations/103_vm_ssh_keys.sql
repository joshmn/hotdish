CREATE TABLE vm_ssh_keys (
  vm_id INTEGER NOT NULL REFERENCES vms(id) ON DELETE CASCADE,
  name TEXT NOT NULL,
  fingerprint TEXT NOT NULL,
  PRIMARY KEY (vm_id, fingerprint)
);
