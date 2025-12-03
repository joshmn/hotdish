CREATE TABLE vm_scripts (
  vm_id INTEGER NOT NULL REFERENCES vms(id) ON DELETE CASCADE,
  script_id INTEGER NOT NULL REFERENCES scripts(id) ON DELETE CASCADE,
  position INTEGER NOT NULL,
  PRIMARY KEY (vm_id, script_id),
  UNIQUE (vm_id, position)
);

CREATE INDEX vm_scripts_script ON vm_scripts (script_id);

INSERT INTO vm_scripts (vm_id, script_id, position)
SELECT id, script_id, 0 FROM vms WHERE script_id IS NOT NULL;
