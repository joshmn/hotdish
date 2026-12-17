module Hotdish
  module VMs
    module Commands
      class AddAddresses
        def initialize(@host_id : Int64, @input : String, @gateway : String, @dns : Array(String), @provider_macs : Hash(String, String), @actor : Audit::Actor, @vlan : Int32? = nil)
        end

        def call : Int64
          vlan = @vlan
          gateway = @gateway
          host_id = @host_id
          PoolValidation.new.check_vlan!(vlan)
          gateway_value = IPv4.parse?(gateway) || raise ValidationError.new("the gateway isn't a valid IP address")
          dns_list = PoolValidation.new.parse_dns(@dns)
          parsed = Inputs::AddressList.new.parse_input(@input)
          gateway_text = IPv4.format(gateway_value)
          macs = Inputs::AddressList.new.normalize_macs(@provider_macs)
          known = parsed.addresses.to_set
          parsed.blocks.each { |block| block.hosts.each { |value| known << value } }
          macs.each_key do |value|
            raise ValidationError.new("a MAC address was given for #{IPv4.format(value)}, but it isn't one of the addresses you entered") unless known.includes?(value)
          end

          groups = [] of {String, String, Int32, Bool, Array(UInt32)}
          parsed.blocks.each do |block|
            groups << {block.to_s, "block", block.prefix, !block.contains?(gateway_value), block.hosts}
          end
          unless parsed.addresses.empty?
            if parsed.addresses == [gateway_value]
              raise ValidationError.new("the gateway can't be the only address in a pool")
            end
            prefix, on_link = Inputs::AddressList.new.derive_prefix(parsed.addresses, gateway_value)
            groups << {Inputs::AddressList.new.list_label(parsed.addresses), "list", prefix, on_link, parsed.addresses}
          end

          ids = begin
            Hotdish.db.transaction do |conn|
              PoolValidation.new.ensure_free_of_other_pools(conn, host_id, groups.flat_map(&.[4]))
              groups.map do |label, kind, prefix, on_link, addresses|
                SubnetRepository.new.insert_pool(conn, host_id, label, kind, prefix, on_link, gateway_text, dns_list, [] of String, addresses, [gateway_value].to_set, macs, vlan)
              end
            end
          rescue error : SQLite3::Exception
            raise ValidationError.new("this host already has one of those pools") if VMs.unique_violation?(error)
            raise error
          end
          groups.each_with_index do |group, index|
            Audit.record("ip_pool.add_addresses", @actor, group[0], PoolValidation.new.vlan_details({"host_id" => host_id.to_s, "gateway" => gateway_text, "subnet_id" => ids[index].to_s}, vlan))
          end
          ids.first
        end
      end
    end
  end
end
