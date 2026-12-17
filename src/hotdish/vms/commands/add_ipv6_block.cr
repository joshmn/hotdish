module Hotdish
  module VMs
    module Commands
      class AddIPv6Block
        def initialize(@host_id : Int64, @cidr : String, @gateway : String, @dns : Array(String), @routed : Bool, @actor : Audit::Actor, @vlan : Int32? = nil, @excluded : Array(String) = [] of String)
        end

        def call : Int64
          excluded = @excluded
          vlan = @vlan
          routed = @routed
          dns = @dns
          gateway = @gateway
          cidr = @cidr
          host_id = @host_id
          PoolValidation.new.check_vlan!(vlan)
          block = IPv6::Cidr.parse(cidr)
          if block.prefix < IpPool::V6_LARGEST_PREFIX
            raise ValidationError.new("#{block} is bigger than any provider hands out. The largest block is a /#{IpPool::V6_LARGEST_PREFIX}")
          end
          if block.prefix > IpPool::V6_SMALLEST_PREFIX
            raise ValidationError.new("#{block} is too small. The smallest block is a /#{IpPool::V6_SMALLEST_PREFIX}")
          end
          if IPv6::LINK_LOCAL.contains?(block.network)
            raise ValidationError.new("#{block} is a link-local block, which only works inside one network. Use the block your provider gave you")
          end
          gateway_value = IPv6.parse?(gateway) || raise ValidationError.new("the gateway isn't a valid IPv6 address (like fe80::1)")
          gateway_link_local = IPv6::LINK_LOCAL.contains?(gateway_value)
          if routed && !gateway_link_local && !block.contains?(gateway_value)
            raise ValidationError.new("for a routed block the gateway is this host's own address from #{block}, like #{IPv6.format(block.at(2_u128))}")
          end
          dns_list = parse_dns6(dns)
          excluded_values = excluded.map(&.strip).reject(&.empty?).map do |entry|
            value = IPv6.parse?(entry) || raise ValidationError.new("excluded address #{entry} isn't an IPv6 address")
            raise ValidationError.new("excluded address #{entry} isn't inside #{block}") unless block.contains?(value)
            IPv6.format(value)
          end.uniq
          gateway_text = IPv6.format(gateway_value)

          subnet_id = begin
            Hotdish.db.transaction do |conn|
              conn.query_all("SELECT cidr FROM subnets WHERE host_id = ? AND family = 6", host_id, as: String).each do |text|
                other = IPv6::Cidr.parse(text)
                if other.contains?(block.network) || block.contains?(other.network)
                  raise ValidationError.new("#{block} overlaps #{other}, which is already on this host")
                end
              end
              conn.exec(
                "INSERT INTO subnets (host_id, cidr, gateway, dns, excluded, kind, prefix, on_link, vlan, family, routed) VALUES (?, ?, ?, ?, ?, 'block', ?, 1, ?, 6, ?)",
                host_id, block.to_s, gateway_text, dns_list.to_json, excluded_values.to_json, block.prefix, vlan, routed ? 1 : 0
              ).last_insert_id
            end
          rescue error : SQLite3::Exception
            raise ValidationError.new("#{block} is already on this host") if VMs.unique_violation?(error)
            raise error
          end
          details = {"host_id" => host_id.to_s, "gateway" => gateway_text, "mode" => routed ? "routed" : "on-link"}
          details["vlan"] = vlan.to_s if vlan
          Audit.record("ip_pool.add_ipv6_block", @actor, block.to_s, details)
          subnet_id
        end

        private def parse_dns6(dns : Array(String)) : Array(String)
          list = dns.flat_map { |entry| entry.split(/[\s,]+/) }.map(&.strip).reject(&.empty?).map do |entry|
            if IPv4.parse?(entry)
              raise ValidationError.new("#{entry} is an IPv4 DNS server. An IPv6 block needs IPv6 DNS servers, like 2606:4700:4700::1111, so VMs without IPv4 can look up names")
            end
            IPv6.parse?(entry).try { |value| IPv6.format(value) } || raise ValidationError.new("#{entry} isn't a valid DNS server address")
          end
          raise ValidationError.new("add at least one IPv6 DNS server") if list.empty?
          list.uniq
        end
      end
    end
  end
end
