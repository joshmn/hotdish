CREATE TABLE firewalls (
  id INTEGER PRIMARY KEY,
  name TEXT NOT NULL UNIQUE COLLATE NOCASE,
  created_at INTEGER NOT NULL DEFAULT (unixepoch()),
  updated_at INTEGER NOT NULL DEFAULT (unixepoch())
);

CREATE TABLE firewall_rules (
  id INTEGER PRIMARY KEY,
  firewall_id INTEGER NOT NULL REFERENCES firewalls(id) ON DELETE CASCADE,
  position INTEGER NOT NULL,
  protocol TEXT NOT NULL CHECK (protocol IN ('tcp', 'udp', 'icmp', 'any')),
  port_from INTEGER CHECK (port_from IS NULL OR (port_from BETWEEN 1 AND 65535)),
  port_to INTEGER CHECK (port_to IS NULL OR (port_to BETWEEN 1 AND 65535)),
  source TEXT NOT NULL DEFAULT 'any',
  note TEXT NOT NULL DEFAULT ''
);

CREATE INDEX firewall_rules_firewall ON firewall_rules (firewall_id, position);

CREATE TABLE vm_firewalls (
  vm_id INTEGER NOT NULL REFERENCES vms(id) ON DELETE CASCADE,
  firewall_id INTEGER NOT NULL REFERENCES firewalls(id) ON DELETE CASCADE,
  PRIMARY KEY (vm_id, firewall_id)
);

CREATE INDEX vm_firewalls_firewall ON vm_firewalls (firewall_id);

CREATE TABLE vm_firewall_state (
  vm_id INTEGER PRIMARY KEY REFERENCES vms(id) ON DELETE CASCADE,
  applied TEXT,
  error TEXT,
  updated_at INTEGER NOT NULL DEFAULT (unixepoch())
);

INSERT INTO firewalls (name) VALUES ('Web'), ('SSH from anywhere'), ('Tailscale only');

INSERT INTO firewall_rules (firewall_id, position, protocol, port_from, source, note)
SELECT id, 0, 'tcp', 80, 'any', 'HTTP' FROM firewalls WHERE name = 'Web';

INSERT INTO firewall_rules (firewall_id, position, protocol, port_from, source, note)
SELECT id, 1, 'tcp', 443, 'any', 'HTTPS' FROM firewalls WHERE name = 'Web';

INSERT INTO firewall_rules (firewall_id, position, protocol, port_from, source, note)
SELECT id, 0, 'tcp', 22, 'any', 'SSH' FROM firewalls WHERE name = 'SSH from anywhere';

INSERT INTO firewall_rules (firewall_id, position, protocol, source, note)
SELECT id, 0, 'any', 'tailnet', 'Anything from your tailnet' FROM firewalls WHERE name = 'Tailscale only';
