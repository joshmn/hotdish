module Hotdish
  module Web
    module Params
      class References
        def host_id(fields : Fields) : Int64?
          raw = Params.text(fields, "host_id", "host")
          return unless raw
          return raw.to_i64 if raw.to_i64?
          Hotdish.db.reader.query_one?("SELECT id FROM hosts WHERE name = ?", raw, as: Int64) || raise Hotdish::VMs::ValidationError.new("no host named #{raw}")
        end

        def existing_host_id(fields : Fields) : Int64
          id = host_id(fields)
          found = id && Hotdish.db.reader.query_one?("SELECT id FROM hosts WHERE id = ?", id, as: Int64)
          found || raise Hotdish::VMs::ValidationError.new("pick a host to move it to")
        end

        def image_id(fields : Fields) : Int64?
          raw = Params.text(fields, "image_id", "image")
          return unless raw
          return raw.to_i64 if raw.to_i64?
          Hotdish::VMs::Images.find_by_name?(raw).try(&.id) || raise Hotdish::VMs::ValidationError.new("no image named #{raw}")
        end

        def script_ids(fields : Fields) : Array(Int64)
          items = Params.list(fields, "script_ids") || Params.list(fields, "scripts") || [Params.text(fields, "script_id", "script")].compact
          items = items.reject { |item| item.downcase == "none" }
          return [] of Int64 if items.empty?
          scripts = Hotdish::VMs::Scripts.all
          items.map do |raw|
            next raw.to_i64 if raw.to_i64?
            scripts.find { |script| script.name == raw }.try(&.id) || raise Hotdish::VMs::ValidationError.new("no startup script named #{raw}")
          end.uniq
        end

        def firewall_ids(fields : Fields) : Array(Int64)
          items = Params.list(fields, "firewall_ids") || Params.list(fields, "firewalls") || [] of String
          items = items.reject { |item| item.downcase == "none" }
          return [] of Int64 if items.empty?
          firewalls = Hotdish::Firewalls::Repo.all
          items.map do |raw|
            next raw.to_i64 if raw.to_i64?
            firewalls.find { |firewall| firewall.name.compare(raw, case_insensitive: true) == 0 }.try(&.id) || raise Hotdish::VMs::ValidationError.new("no firewall named #{raw}")
          end.uniq
        end

        def ssh_key_ids(fields : Fields) : Array(Int64)?
          items = Params.list(fields, "ssh_key_ids") || Params.list(fields, "ssh_keys")
          if items.nil?
            return Params.text(fields, "ssh_keys_sent") ? [] of Int64 : nil
          end
          return [] of Int64 if items.empty?
          keys = Hotdish::SSHKeys.all
          items.map do |raw|
            next raw.to_i64 if raw.to_i64?
            keys.find { |key| key.name.compare(raw, case_insensitive: true) == 0 }.try(&.id) || raise Hotdish::VMs::ValidationError.new("no SSH key named #{raw}")
          end.uniq
        end

        def private_network_ids(fields : Fields) : Array(Int64)
          items = Params.list(fields, "private_network_ids") || Params.list(fields, "private_networks") || [] of String
          return [] of Int64 if items.empty?
          networks = Hotdish::PrivateNetworks::Repo.all
          wanted_host = host_id(fields)
          items.map do |raw|
            next raw.to_i64 if raw.to_i64?
            found = networks.select { |network| network.name == raw && (wanted_host.nil? || network.host_id == wanted_host) }
            raise Hotdish::VMs::ValidationError.new("no private network named #{raw}") if found.empty?
            raise Hotdish::VMs::ValidationError.new("more than one host has a private network named #{raw}, name the host too") if found.size > 1
            found.first.id
          end.uniq
        end
      end
    end
  end
end
