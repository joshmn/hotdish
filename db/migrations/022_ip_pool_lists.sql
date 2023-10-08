ALTER TABLE subnets ADD COLUMN kind TEXT NOT NULL DEFAULT 'block' CHECK (kind IN ('block', 'list'));

ALTER TABLE subnets ADD COLUMN prefix INTEGER;

ALTER TABLE subnets ADD COLUMN on_link INTEGER NOT NULL DEFAULT 0;

UPDATE subnets SET prefix = CAST(substr(cidr, instr(cidr, '/') + 1) AS INTEGER);

ALTER TABLE ips ADD COLUMN provider_mac TEXT;

ALTER TABLE ips ADD COLUMN is_primary INTEGER NOT NULL DEFAULT 0;

UPDATE ips SET is_primary = 1 WHERE state IN ('used', 'reserved') AND vm_id IS NOT NULL;
