module Hotdish
  module Web
    module Presenters
      module HostLookup
        def self.connected_host!(reference : String) : Host
          ref = reference.strip
          id = ref.to_i64? || Hotdish.db.reader.query_one?("SELECT id FROM hosts WHERE name = ?", ref, as: Int64)
          raise Hotdish::VMs::NotFoundError.new("that host doesn't exist") unless id
          Hotdish::Hosts.get?(id) || raise Hotdish::VMs::Error.new("that host isn't connected right now")
        end
      end
    end
  end
end
