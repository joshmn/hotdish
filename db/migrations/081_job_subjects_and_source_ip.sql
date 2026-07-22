ALTER TABLE jobs ADD COLUMN source_ip TEXT;
ALTER TABLE jobs ADD COLUMN token_name TEXT;
ALTER TABLE jobs ADD COLUMN subject_type TEXT;
ALTER TABLE jobs ADD COLUMN subject_id INTEGER;
ALTER TABLE jobs ADD COLUMN subject_label TEXT;

UPDATE jobs SET
  subject_type = 'backup',
  subject_id = (SELECT b.id FROM backups b WHERE b.id = CAST(json_extract(jobs.params, '$.backup_id') AS INTEGER)),
  subject_label = (SELECT b.vm_name || ' backup ' || strftime('%Y%m%dT%H%M%SZ', b.started_at, 'unixepoch') FROM backups b WHERE b.id = CAST(json_extract(jobs.params, '$.backup_id') AS INTEGER))
WHERE kind IN ('backup', 'restore', 'backup_delete')
  AND json_valid(params)
  AND EXISTS (SELECT 1 FROM backups b WHERE b.id = CAST(json_extract(jobs.params, '$.backup_id') AS INTEGER));

UPDATE jobs SET
  subject_type = 'backup',
  subject_id = (SELECT d.backup_id FROM drills d WHERE d.id = CAST(json_extract(jobs.params, '$.drill_id') AS INTEGER)),
  subject_label = (SELECT b.vm_name || ' backup ' || strftime('%Y%m%dT%H%M%SZ', b.started_at, 'unixepoch') FROM drills d JOIN backups b ON b.id = d.backup_id WHERE d.id = CAST(json_extract(jobs.params, '$.drill_id') AS INTEGER))
WHERE kind = 'drill'
  AND json_valid(params)
  AND EXISTS (SELECT 1 FROM drills d JOIN backups b ON b.id = d.backup_id WHERE d.id = CAST(json_extract(jobs.params, '$.drill_id') AS INTEGER));

UPDATE jobs SET
  subject_type = 'private_network',
  subject_id = CAST(json_extract(params, '$.network_id') AS INTEGER),
  subject_label = COALESCE((SELECT n.name FROM private_networks n WHERE n.id = CAST(json_extract(jobs.params, '$.network_id') AS INTEGER)), json_extract(params, '$.network'))
WHERE subject_type IS NULL
  AND kind LIKE 'private_network.%'
  AND json_valid(params)
  AND json_extract(params, '$.network_id') IS NOT NULL;

UPDATE jobs SET
  subject_type = 'image',
  subject_id = (SELECT i.id FROM images i WHERE i.name = json_extract(jobs.params, '$.image')),
  subject_label = json_extract(params, '$.image')
WHERE subject_type IS NULL
  AND kind = 'image.refresh'
  AND json_valid(params)
  AND json_extract(params, '$.image') IS NOT NULL;

UPDATE jobs SET
  subject_type = 'vm',
  subject_id = vm_id,
  subject_label = COALESCE(vm_name, (SELECT v.name FROM vms v WHERE v.id = jobs.vm_id), 'vm ' || vm_id)
WHERE subject_type IS NULL AND vm_id IS NOT NULL;

UPDATE jobs SET
  subject_type = 'vm',
  subject_id = NULL,
  subject_label = vm_name
WHERE subject_type IS NULL AND vm_name IS NOT NULL;

UPDATE jobs SET
  subject_type = 'host',
  subject_id = host_id,
  subject_label = COALESCE((SELECT h.name FROM hosts h WHERE h.id = jobs.host_id), 'host ' || host_id)
WHERE subject_type IS NULL;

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

ALTER TABLE api_tokens ADD COLUMN last_used_ip TEXT;
