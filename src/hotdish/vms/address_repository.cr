module Hotdish
  module VMs
    class AddressRepository
      def addresses(subnet_id : Int64) : Array(IpPool::Address)
        Hotdish.db.reader.query_all("#{IpPool::ADDRESS_SELECT} WHERE i.subnet_id = ? ORDER BY i.position", subnet_id) { |rs| IpPool::Address.from_rs(rs) }
      end

      def addresses_for(vm_id : Int64) : Array(IpPool::Address)
        Hotdish.db.reader.query_all(
          "#{IpPool::ADDRESS_SELECT} WHERE i.vm_id = ? AND i.state IN ('used', 'reserved') ORDER BY i.is_primary DESC, i.id", vm_id
        ) { |rs| IpPool::Address.from_rs(rs) }
      end

      def address_for(vm_id : Int64) : IpPool::Address?
        Hotdish.db.reader.query_one?(
          "#{IpPool::ADDRESS_SELECT} WHERE i.vm_id = ? AND i.state IN ('used', 'reserved') ORDER BY i.is_primary DESC, i.state = 'reserved', i.id LIMIT 1", vm_id
        ) { |rs| IpPool::Address.from_rs(rs) }
      end

      def find_by_id?(id : Int64) : IpPool::Address?
        Hotdish.db.reader.query_one?("#{IpPool::ADDRESS_SELECT} WHERE i.id = ?", id) { |rs| IpPool::Address.from_rs(rs) }
      end

      def reserved_for(vm_id : Int64) : IpPool::Address?
        Hotdish.db.reader.query_one?(
          "#{IpPool::ADDRESS_SELECT} WHERE i.vm_id = ? AND i.state = 'reserved' ORDER BY i.id LIMIT 1", vm_id
        ) { |rs| IpPool::Address.from_rs(rs) }
      end

      def find_address?(host_id : Int64, address : String) : IpPool::Address?
        normalized = IPv6.normalize_any(address) || return nil
        Hotdish.db.reader.query_one?(
          "#{IpPool::ADDRESS_SELECT} WHERE s.host_id = ? AND i.address = ?", host_id, normalized
        ) { |rs| IpPool::Address.from_rs(rs) }
      end

      def vlan_match_for(vm_id : Int64) : IpPool::VlanMatch
        current = address_for(vm_id)
        current ? IpPool::VlanMatch.only(current.vlan) : IpPool::VlanMatch.any
      end

      def vlan_label(vlan : Int32?) : String
        vlan ? "VLAN #{vlan}" : "no VLAN"
      end

      def assign(conn : DB::Connection, row_id : Int64, vm_id : Int64, primary : Bool) : IpPool::Address
        updated = conn.exec(
          "UPDATE ips SET state = 'reserved', vm_id = ?, is_primary = ?, updated_at = unixepoch() WHERE id = ? AND state = 'free'",
          vm_id, primary ? 1 : 0, row_id
        ).rows_affected
        raise PoolEmptyError.new("that address was just taken. Try again") unless updated == 1
        conn.query_one("#{IpPool::ADDRESS_SELECT} WHERE i.id = ?", row_id) { |rs| IpPool::Address.from_rs(rs) }
      end

      def mark_used(address_id : Int64) : Nil
        Hotdish.db.writer.exec("UPDATE ips SET state = 'used', updated_at = unixepoch() WHERE id = ? AND vm_id IS NOT NULL", address_id)
      end

      def release(vm_id : Int64) : Nil
        Hotdish.db.transaction { |conn| release_in(conn, vm_id) }
      end

      def release_in(conn : DB::Connection, vm_id : Int64) : Nil
        conn.exec(IpPool::RELEASE_VM_SQL, vm_id)
        conn.exec(IpPool::DROP_FREE_V6_SQL)
      end

      def release_address(address_id : Int64) : Nil
        Hotdish.db.transaction do |conn|
          conn.exec(IpPool::RELEASE_ADDRESS_SQL, address_id)
          conn.exec(IpPool::DROP_FREE_V6_SQL)
        end
      end

      def complete_change(old_address_id : Int64, new_address_id : Int64, vm_id : Int64) : Nil
        Hotdish.db.transaction do |conn|
          primary = conn.query_one?("SELECT is_primary FROM ips WHERE id = ? AND vm_id = ?", old_address_id, vm_id, as: Int64) || 1_i64
          conn.exec("#{IpPool::RELEASE_ADDRESS_SQL} AND vm_id = ?", old_address_id, vm_id)
          conn.exec("UPDATE ips SET state = 'used', is_primary = ?, updated_at = unixepoch() WHERE id = ? AND vm_id = ?", primary, new_address_id, vm_id)
          conn.exec(IpPool::DROP_FREE_V6_SQL)
        end
      end

      def free_count(host_id : Int64) : Int32
        Hotdish.db.reader.scalar(
          "SELECT COUNT(*) FROM ips i JOIN subnets s ON s.id = i.subnet_id WHERE s.host_id = ? AND s.family = 4 AND i.state = 'free'", host_id
        ).as(Int64).to_i32
      end

      def free_extra_count(host_id : Int64, same_vlan : IpPool::VlanMatch, vm_mac : String?) : Int32
        sql = "SELECT COUNT(*) FROM ips i JOIN subnets s ON s.id = i.subnet_id WHERE s.host_id = ? AND s.family = 4 AND i.state = 'free'"
        args = [host_id] of DB::Any
        if vm_mac
          sql += " AND (i.provider_mac IS NULL OR i.provider_mac = ?)"
          args << vm_mac.downcase
        else
          sql += " AND i.provider_mac IS NULL"
        end
        if same_vlan.strict?
          sql += " AND s.vlan IS ?"
          args << same_vlan.vlan.try(&.to_i64)
        end
        Hotdish.db.reader.scalar(sql, args: args).as(Int64).to_i32
      end

      def release_reserved_on(conn : DB::Connection, host_id : Int64, vm_id : Int64) : Nil
        conn.exec(
          "UPDATE ips SET state = 'free', vm_id = NULL, is_primary = 0, updated_at = unixepoch() WHERE vm_id = ? AND state = 'reserved' AND subnet_id IN (SELECT id FROM subnets WHERE host_id = ?)",
          vm_id, host_id
        )
        conn.exec(IpPool::DROP_FREE_V6_SQL)
      end

      def lead_for(vm_id : Int64, family : Int32) : IpPool::Address?
        addresses_for(vm_id).find { |entry| entry.family == family }
      end

      def release_ipv6_reserved_on(conn : DB::Connection, host_id : Int64, vm_id : Int64) : Nil
        conn.exec(
          "DELETE FROM ips WHERE vm_id = ? AND state = 'reserved' AND subnet_id IN (SELECT id FROM subnets WHERE host_id = ? AND family = 6)", vm_id, host_id
        )
      end

      def mark_reserved_used(vm_id : Int64) : Nil
        Hotdish.db.writer.exec("UPDATE ips SET state = 'used', updated_at = unixepoch() WHERE vm_id = ? AND state = 'reserved'", vm_id)
      end

      def ipv6_for(vm_id : Int64) : IpPool::Address?
        addresses_for(vm_id).find(&.ipv6?)
      end
    end
  end
end
