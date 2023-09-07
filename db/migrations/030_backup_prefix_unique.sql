CREATE UNIQUE INDEX backups_object_prefix ON backups (object_prefix) WHERE kind != 'database' AND object_prefix != '';
