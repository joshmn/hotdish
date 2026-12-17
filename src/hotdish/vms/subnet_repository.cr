module Hotdish
  module VMs
    class SubnetRepository
      def insert_pool(conn : DB::Connection, host_id : Int64, label : String, kind : String, prefix : Int32, on_link : Bool, gateway : String, dns : Array(String), excluded : Array(String), addresses : Array(UInt32), excluded_lookup : Set(UInt32), macs : Hash(UInt32, String), vlan : Int32?) : Int64
        id = conn.exec(
          "INSERT INTO subnets (host_id, cidr, gateway, dns, excluded, kind, prefix, on_link, vlan) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
          host_id, label, gateway, dns.to_json, excluded.to_json, kind, prefix, on_link ? 1 : 0, vlan
        ).last_insert_id
        addresses.each_with_index do |value, index|
          state = excluded_lookup.includes?(value) ? "excluded" : "free"
          conn.exec(
            "INSERT INTO ips (subnet_id, address, position, state, provider_mac) VALUES (?, ?, ?, ?, ?)",
            id, IPv4.format(value), index + 1, state, macs[value]?
          )
        end
        id
      end

      def subnets(host_id : Int64? = nil) : Array(IpPool::Subnet)
        sql = "SELECT #{IpPool::Subnet::COLUMNS} FROM subnets"
        if host_id
          Hotdish.db.reader.query_all("#{sql} WHERE host_id = ? ORDER BY id", host_id) { |rs| IpPool::Subnet.from_rs(rs) }
        else
          Hotdish.db.reader.query_all("#{sql} ORDER BY id") { |rs| IpPool::Subnet.from_rs(rs) }
        end
      end

      def find_subnet?(id : Int64) : IpPool::Subnet?
        Hotdish.db.reader.query_one?("SELECT #{IpPool::Subnet::COLUMNS} FROM subnets WHERE id = ?", id) { |rs| IpPool::Subnet.from_rs(rs) }
      end

      def ipv6_blocks(host_id : Int64) : Array(IpPool::Subnet)
        subnets(host_id).select(&.ipv6?)
      end

      def ipv6_block?(host_id : Int64, same_vlan : IpPool::VlanMatch = IpPool::VlanMatch.any) : Bool
        ipv6_blocks(host_id).any? { |subnet| same_vlan.allows?(subnet.vlan) }
      end

      def ipv6_block_in?(conn : DB::Connection, host_id : Int64, same_vlan : IpPool::VlanMatch = IpPool::VlanMatch.any) : Bool
        conn.query_all("SELECT vlan FROM subnets WHERE host_id = ? AND family = 6", host_id, as: Int64?).any? do |vlan|
          same_vlan.allows?(vlan.try(&.to_i32))
        end
      end

      def ipv6_room?(host_id : Int64, same_vlan : IpPool::VlanMatch = IpPool::VlanMatch.any) : IpPool::Subnet?
        ipv6_blocks(host_id).find do |subnet|
          next false unless same_vlan.allows?(subnet.vlan)
          block = IPv6::Cidr.parse(subnet.cidr)
          next true if block.size > IpPool::V6_RANDOM_FLOOR * 2
          inside = (subnet.excluded + [subnet.gateway]).uniq.count { |entry| IPv6.parse?(entry).try { |value| block.contains?(value) } }
          block.size - 1 > (used_count(subnet.id) + inside).to_u128
        end
      end

      def used_count(subnet_id : Int64) : Int32
        Hotdish.db.reader.scalar("SELECT COUNT(*) FROM ips WHERE subnet_id = ? AND state IN ('used', 'reserved')", subnet_id).as(Int64).to_i32
      end
    end
  end
end
