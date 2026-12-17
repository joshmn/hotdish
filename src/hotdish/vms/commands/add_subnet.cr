module Hotdish
  module VMs
    module Commands
      class AddSubnet
        def initialize(@host_id : Int64, @cidr : String, @gateway : String, @dns : Array(String), @excluded : Array(String), @actor : Audit::Actor, @vlan : Int32? = nil)
        end

        def call : Int64
          vlan = @vlan
          excluded = @excluded
          gateway = @gateway
          host_id = @host_id
          PoolValidation.new.check_vlan!(vlan)
          parsed = IPv4::Cidr.parse(@cidr)
          if parsed.prefix < IpPool::MAX_HOSTS_PREFIX
            raise ValidationError.new("#{parsed} is too big. The largest subnet is a /#{IpPool::MAX_HOSTS_PREFIX}")
          end
          if parsed.prefix > IpPool::MIN_HOSTS_PREFIX
            raise ValidationError.new("#{parsed} is too small. The smallest subnet is a /#{IpPool::MIN_HOSTS_PREFIX}")
          end
          gateway_value = IPv4.parse?(gateway) || raise ValidationError.new("the gateway isn't a valid IP address")
          raise ValidationError.new("gateway #{gateway} isn't inside #{parsed}") unless parsed.contains?(gateway_value)
          dns_list = PoolValidation.new.parse_dns(@dns)
          excluded_values = excluded.map(&.strip).reject(&.empty?).map do |entry|
            value = IPv4.parse(entry)
            raise ValidationError.new("excluded address #{entry} isn't inside #{parsed}") unless parsed.contains?(value)
            value
          end
          gateway_text = IPv4.format(gateway_value)
          excluded_text = excluded_values.map { |value| IPv4.format(value) }.uniq
          excluded_lookup = (excluded_values + [gateway_value]).to_set

          subnet_id = begin
            Hotdish.db.transaction do |conn|
              PoolValidation.new.ensure_free_of_other_pools(conn, host_id, parsed.hosts)
              SubnetRepository.new.insert_pool(conn, host_id, parsed.to_s, "block", parsed.prefix, false, gateway_text, dns_list, excluded_text,
                parsed.hosts, excluded_lookup, {} of UInt32 => String, vlan)
            end
          rescue error : SQLite3::Exception
            raise ValidationError.new("this host already has #{parsed}") if VMs.unique_violation?(error)
            raise error
          end
          Audit.record("ip_pool.add_subnet", @actor, parsed.to_s, PoolValidation.new.vlan_details({"host_id" => host_id.to_s, "gateway" => gateway_text}, vlan))
          subnet_id
        end
      end
    end
  end
end
