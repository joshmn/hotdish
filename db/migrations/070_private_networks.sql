CREATE TABLE private_networks (
  id INTEGER PRIMARY KEY,
  host_id INTEGER NOT NULL REFERENCES hosts(id),
  name TEXT NOT NULL,
  cidr TEXT NOT NULL,
  created_at INTEGER NOT NULL DEFAULT (CAST(strftime('%s', 'now') AS INTEGER)),
  UNIQUE (host_id, name)
);

CREATE TABLE private_network_members (
  network_id INTEGER NOT NULL REFERENCES private_networks(id) ON DELETE CASCADE,
  vm_id INTEGER NOT NULL REFERENCES vms(id) ON DELETE CASCADE,
  address TEXT NOT NULL,
  mac TEXT NOT NULL,
  created_at INTEGER NOT NULL DEFAULT (CAST(strftime('%s', 'now') AS INTEGER)),
  PRIMARY KEY (network_id, vm_id),
  UNIQUE (network_id, address)
);

CREATE INDEX private_network_members_vm ON private_network_members (vm_id);
CREATE UNIQUE INDEX private_network_members_mac ON private_network_members (mac);
