require "./ip_pool"

module Hotdish
  module VMs
    module IpPool
      V6_LARGEST_PREFIX  =         32
      V6_SMALLEST_PREFIX =        124
      V6_RANDOM_FLOOR    = 0x100_u128
      V6_RANDOM_TRIES    =         64

      def self.add_ipv6_block(host_id : Int64, cidr : String, gateway : String, dns : Array(String), routed : Bool, actor : Audit::Actor,
                              vlan : Int32? = nil, excluded : Array(String) = [] of String) : Int64
        check_vlan!(vlan)
        block = IPv6::Cidr.parse(cidr)
        if block.prefix < V6_LARGEST_PREFIX
          raise ValidationError.new("#{block} is bigger than any provider hands out. The largest block is a /#{V6_LARGEST_PREFIX}")
        end
        if block.prefix > V6_SMALLEST_PREFIX
          raise ValidationError.new("#{block} is too small. The smallest block is a /#{V6_SMALLEST_PREFIX}")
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
        Audit.record("ip_pool.add_ipv6_block", actor, block.to_s, details)
        subnet_id
      end

      def self.ipv6_blocks(host_id : Int64) : Array(Subnet)
        subnets(host_id).select(&.ipv6?)
      end

      def self.ipv6_block?(host_id : Int64, same_vlan : VlanMatch = VlanMatch.any) : Bool
        ipv6_blocks(host_id).any? { |subnet| same_vlan.allows?(subnet.vlan) }
      end

      def self.ipv6_block_in?(conn : DB::Connection, host_id : Int64, same_vlan : VlanMatch = VlanMatch.any) : Bool
        conn.query_all("SELECT vlan FROM subnets WHERE host_id = ? AND family = 6", host_id, as: Int64?).any? do |vlan|
          same_vlan.allows?(vlan.try(&.to_i32))
        end
      end

      def self.ipv6_room?(host_id : Int64, same_vlan : VlanMatch = VlanMatch.any) : Subnet?
        ipv6_blocks(host_id).find do |subnet|
          next false unless same_vlan.allows?(subnet.vlan)
          block = IPv6::Cidr.parse(subnet.cidr)
          next true if block.size > V6_RANDOM_FLOOR * 2
          inside = (subnet.excluded + [subnet.gateway]).uniq.count { |entry| IPv6.parse?(entry).try { |value| block.contains?(value) } }
          block.size - 1 > (used_count(subnet.id) + inside).to_u128
        end
      end

      def self.release_ipv6_reserved_on(conn : DB::Connection, host_id : Int64, vm_id : Int64) : Nil
        conn.exec(
          "DELETE FROM ips WHERE vm_id = ? AND state = 'reserved' AND subnet_id IN (SELECT id FROM subnets WHERE host_id = ? AND family = 6)", vm_id, host_id
        )
      end

      def self.mark_reserved_used(vm_id : Int64) : Nil
        Hotdish.db.writer.exec(
          "UPDATE ips SET state = 'used', updated_at = unixepoch() WHERE vm_id = ? AND state = 'reserved' AND subnet_id IN (SELECT id FROM subnets WHERE family = 6)", vm_id
        )
      end

      def self.ipv6_for(vm_id : Int64) : Address?
        addresses_for(vm_id).find(&.ipv6?)
      end

      def self.used_count(subnet_id : Int64) : Int32
        Hotdish.db.reader.scalar("SELECT COUNT(*) FROM ips WHERE subnet_id = ? AND state IN ('used', 'reserved')", subnet_id).as(Int64).to_i32
      end

      def self.reserve_ipv6(host_id : Int64, vm_id : Int64, address : String? = nil, same_vlan : VlanMatch = VlanMatch.any, primary : Bool = false) : Address
        Hotdish.db.transaction { |conn| reserve_ipv6_in(conn, host_id, vm_id, address, same_vlan, primary) }
      end

      def self.reserve_ipv6_in(conn : DB::Connection, host_id : Int64, vm_id : Int64, address : String? = nil, same_vlan : VlanMatch = VlanMatch.any, primary : Bool = false) : Address
        blocks = conn.query_all("SELECT #{Subnet::COLUMNS} FROM subnets WHERE host_id = ? AND family = 6 ORDER BY id", host_id) { |rs| Subnet.from_rs(rs) }
        if blocks.empty?
          raise PoolEmptyError.new("this host has no IPv6 block. Add the one your provider gave you on the Network page first")
        end
        usable = blocks.select { |subnet| same_vlan.allows?(subnet.vlan) }
        if usable.empty?
          raise PoolEmptyError.new("this host has no IPv6 block on #{vlan_label(same_vlan.vlan)}, which this VM's network card is on. Add one with that VLAN ID first")
        end
        if text = address.presence
          subnet, value = claim_ipv6_specific(conn, blocks, usable, same_vlan, text)
        else
          subnet = usable.first
          value = pick_ipv6(conn, subnet)
        end
        insert_ipv6(conn, subnet, value, vm_id, primary)
      end

      private def self.claim_ipv6_specific(conn : DB::Connection, blocks : Array(Subnet), usable : Array(Subnet), same_vlan : VlanMatch, text : String) : {Subnet, UInt128}
        value = IPv6.parse?(text) || raise ValidationError.new("#{text.strip.inspect} isn't an IPv6 address")
        formatted = IPv6.format(value)
        subnet = blocks.find { |candidate| IPv6::Cidr.parse(candidate.cidr).contains?(value) }
        raise ValidationError.new("#{formatted} isn't in any IPv6 block on this host") unless subnet
        unless usable.includes?(subnet)
          raise ValidationError.new("#{formatted} is on #{vlan_label(subnet.vlan)} but this VM's network card is on #{vlan_label(same_vlan.vlan)}. Pick an address from a block on the same VLAN")
        end
        raise ValidationError.new("#{formatted} is the gateway") if formatted == subnet.gateway
        raise ValidationError.new("#{formatted} is excluded from the block") if subnet.excluded.includes?(formatted)
        block = IPv6::Cidr.parse(subnet.cidr)
        raise ValidationError.new("#{formatted} is the first address of #{block}, which routers keep for themselves") if value == block.network && block.prefix < 127
        state = conn.query_one?("SELECT state FROM ips WHERE subnet_id = ? AND address = ?", subnet.id, formatted, as: String)
        raise ValidationError.new("#{formatted} is already in use") if state && state != "free"
        {subnet, value}
      end

      private def self.pick_ipv6(conn : DB::Connection, subnet : Subnet) : UInt128
        block = IPv6::Cidr.parse(subnet.cidr)
        taken = conn.query_all("SELECT address FROM ips WHERE subnet_id = ? AND state IN ('used', 'reserved')", subnet.id, as: String).to_set
        blocked = taken + subnet.excluded.to_set
        blocked << subnet.gateway
        if block.size > V6_RANDOM_FLOOR * 2
          span = block.size - V6_RANDOM_FLOOR
          V6_RANDOM_TRIES.times do
            value = block.at(V6_RANDOM_FLOOR + random_u128 % span)
            return value unless blocked.includes?(IPv6.format(value))
          end
        else
          offset = 1_u128
          while offset < block.size
            value = block.at(offset)
            return value unless blocked.includes?(IPv6.format(value))
            offset += 1
          end
        end
        raise PoolEmptyError.new("#{block} has no free addresses left")
      end

      private def self.insert_ipv6(conn : DB::Connection, subnet : Subnet, value : UInt128, vm_id : Int64, primary : Bool) : Address
        text = IPv6.format(value)
        conn.exec("DELETE FROM ips WHERE subnet_id = ? AND address = ? AND state = 'free'", subnet.id, text)
        position = conn.scalar("SELECT COALESCE(MAX(position), 0) + 1 FROM ips WHERE subnet_id = ?", subnet.id).as(Int64)
        id = conn.exec(
          "INSERT INTO ips (subnet_id, address, position, state, vm_id, is_primary) VALUES (?, ?, ?, 'reserved', ?, ?)",
          subnet.id, text, position, vm_id, primary ? 1 : 0
        ).last_insert_id
        conn.query_one("#{ADDRESS_SELECT} WHERE i.id = ?", id) { |rs| Address.from_rs(rs) }
      rescue error : SQLite3::Exception
        raise PoolEmptyError.new("#{text} was just taken. Try again") if VMs.unique_violation?(error)
        raise error
      end

      private def self.random_u128 : UInt128
        bytes = Random::Secure.random_bytes(16)
        bytes.reduce(0_u128) { |value, byte| (value << 8) | byte.to_u128 }
      end

      private def self.parse_dns6(dns : Array(String)) : Array(String)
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
