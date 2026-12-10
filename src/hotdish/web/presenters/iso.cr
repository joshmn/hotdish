module Hotdish
  module Web
    module Presenters
      module Iso
        def self.to_json_hash(iso : Hotdish::Isos::Iso, used_by : Array(String) = Hotdish::Isos::Repo.users(iso.id)) : NamedTuple
          {
            id:         iso.id,
            host_id:    iso.host_id,
            name:       iso.name,
            size_bytes: iso.size_bytes,
            sha256:     iso.sha256,
            source:     iso.source,
            source_url: iso.source_url,
            status:     iso.status,
            job_id:     iso.job_id,
            error:      iso.error,
            created_by: iso.created_by,
            created_at: iso.created_at,
            used_by:    used_by,
          }
        end
      end
    end
  end
end
