ALTER TABLE vms ADD COLUMN username TEXT NOT NULL DEFAULT '';

UPDATE vms SET username = COALESCE((SELECT default_username FROM images WHERE images.id = vms.image_id), 'ubuntu');
