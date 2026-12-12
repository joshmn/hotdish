INSERT OR IGNORE INTO settings (key, value, encrypted, updated_at)
SELECT 'tailscale.panel_address', 'false', 0, unixepoch()
WHERE EXISTS (SELECT 1 FROM settings WHERE key = 'tailscale.oauth_client_id' AND value <> '');
