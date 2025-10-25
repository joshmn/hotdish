ALTER TABLE hosts ADD COLUMN address TEXT;
ALTER TABLE hosts ADD COLUMN connected_from TEXT;
UPDATE hosts SET address = (
  SELECT json_extract(j.params, '$.address') FROM jobs j
  WHERE j.kind = 'host.install' AND j.status = 'succeeded'
    AND COALESCE(json_extract(j.params, '$.name'), '') IN (hosts.name, '')
  ORDER BY j.id DESC LIMIT 1
) WHERE kind = 'remote' AND address IS NULL;
