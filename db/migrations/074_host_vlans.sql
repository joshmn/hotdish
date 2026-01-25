CREATE TABLE host_vlans (
  host_id INTEGER NOT NULL REFERENCES hosts(id) ON DELETE CASCADE,
  vlan INTEGER NOT NULL CHECK (vlan BETWEEN 1 AND 4094),
  created_at INTEGER NOT NULL DEFAULT (unixepoch()),
  PRIMARY KEY (host_id, vlan)
);

INSERT OR IGNORE INTO host_vlans (host_id, vlan)
SELECT DISTINCT v.host_id, s.vlan
FROM ips i
JOIN subnets s ON s.id = i.subnet_id
JOIN vms v ON v.id = i.vm_id
WHERE s.vlan IS NOT NULL AND i.state IN ('reserved', 'used') AND v.host_id IS NOT NULL;
