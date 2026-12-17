module Hotdish
  module VMs
    class IPv6Allocator
      def reserve_ipv6(host_id : Int64, vm_id : Int64, address : String? = nil, same_vlan : IpPool::VlanMatch = IpPool::VlanMatch.any, primary : Bool = false) : IpPool::Address
        Hotdish.db.transaction { |conn| reserve_ipv6_in(conn, host_id, vm_id, address, same_vlan, primary) }
      end

      def reserve_ipv6_in(conn : DB::Connection, host_id : Int64, vm_id : Int64, address : String? = nil, same_vlan : IpPool::VlanMatch = IpPool::VlanMatch.any, primary : Bool = false) : IpPool::Address
        blocks = conn.query_all("SELECT #{IpPool::Subnet::COLUMNS} FROM subnets WHERE host_id = ? AND family = 6 ORDER BY id", host_id) { |rs| IpPool::Subnet.from_rs(rs) }
        if blocks.empty?
          raise PoolEmptyError.new("this host has no IPv6 block. Add the one your provider gave you on the Network page first")
        end
        usable = blocks.select { |subnet| same_vlan.allows?(subnet.vlan) }
        if usable.empty?
          raise PoolEmptyError.new("this host has no IPv6 block on #{AddressRepository.new.vlan_label(same_vlan.vlan)}, which this VM's network card is on. Add one with that VLAN ID first")
        end
        if text = address.presence
          subnet, value = claim_ipv6_specific(conn, blocks, usable, same_vlan, text)
        else
          subnet = usable.first
          value = pick_ipv6(conn, subnet)
        end
        insert_ipv6(conn, subnet, value, vm_id, primary)
      end

      private def claim_ipv6_specific(conn : DB::Connection, blocks : Array(IpPool::Subnet), usable : Array(IpPool::Subnet), same_vlan : IpPool::VlanMatch, text : String) : {IpPool::Subnet, UInt128}
        value = IPv6.parse?(text) || raise ValidationError.new("#{text.strip.inspect} isn't an IPv6 address")
        formatted = IPv6.format(value)
        subnet = blocks.find { |candidate| IPv6::Cidr.parse(candidate.cidr).contains?(value) }
        raise ValidationError.new("#{formatted} isn't in any IPv6 block on this host") unless subnet
        unless usable.includes?(subnet)
          raise ValidationError.new("#{formatted} is on #{AddressRepository.new.vlan_label(subnet.vlan)} but this VM's network card is on #{AddressRepository.new.vlan_label(same_vlan.vlan)}. Pick an address from a block on the same VLAN")
        end
        raise ValidationError.new("#{formatted} is the gateway") if formatted == subnet.gateway
        raise ValidationError.new("#{formatted} is excluded from the block") if subnet.excluded.includes?(formatted)
        block = IPv6::Cidr.parse(subnet.cidr)
        raise ValidationError.new("#{formatted} is the first address of #{block}, which routers keep for themselves") if value == block.network && block.prefix < 127
        state = conn.query_one?("SELECT state FROM ips WHERE subnet_id = ? AND address = ?", subnet.id, formatted, as: String)
        raise ValidationError.new("#{formatted} is already in use") if state && state != "free"
        {subnet, value}
      end

      private def pick_ipv6(conn : DB::Connection, subnet : IpPool::Subnet) : UInt128
        block = IPv6::Cidr.parse(subnet.cidr)
        taken = conn.query_all("SELECT address FROM ips WHERE subnet_id = ? AND state IN ('used', 'reserved')", subnet.id, as: String).to_set
        blocked = taken + subnet.excluded.to_set
        blocked << subnet.gateway
        if block.size > IpPool::V6_RANDOM_FLOOR * 2
          span = block.size - IpPool::V6_RANDOM_FLOOR
          IpPool::V6_RANDOM_TRIES.times do
            value = block.at(IpPool::V6_RANDOM_FLOOR + random_u128 % span)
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

      private def insert_ipv6(conn : DB::Connection, subnet : IpPool::Subnet, value : UInt128, vm_id : Int64, primary : Bool) : IpPool::Address
        text = IPv6.format(value)
        conn.exec("DELETE FROM ips WHERE subnet_id = ? AND address = ? AND state = 'free'", subnet.id, text)
        position = conn.scalar("SELECT COALESCE(MAX(position), 0) + 1 FROM ips WHERE subnet_id = ?", subnet.id).as(Int64)
        id = conn.exec(
          "INSERT INTO ips (subnet_id, address, position, state, vm_id, is_primary) VALUES (?, ?, ?, 'reserved', ?, ?)",
          subnet.id, text, position, vm_id, primary ? 1 : 0
        ).last_insert_id
        conn.query_one("#{IpPool::ADDRESS_SELECT} WHERE i.id = ?", id) { |rs| IpPool::Address.from_rs(rs) }
      rescue error : SQLite3::Exception
        raise PoolEmptyError.new("#{text} was just taken. Try again") if VMs.unique_violation?(error)
        raise error
      end

      private def random_u128 : UInt128
        bytes = Random::Secure.random_bytes(16)
        bytes.reduce(0_u128) { |value, byte| (value << 8) | byte.to_u128 }
      end
    end
  end
end
