ALTER TABLE hosts ADD COLUMN tailscale INTEGER;
ALTER TABLE hosts ADD COLUMN hardening_overrides TEXT;
ALTER TABLE hosts ADD COLUMN hardening_choices_ok INTEGER NOT NULL DEFAULT 0;
ALTER TABLE hosts ADD COLUMN hardened_choices TEXT;
ALTER TABLE host_installs ADD COLUMN tailscale INTEGER NOT NULL DEFAULT 1;
