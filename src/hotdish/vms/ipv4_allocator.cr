module Hotdish
  module VMs
    class IPv4Allocator
      def reserve(host_id : Int64, vm_id : Int64, address : String? = nil, primary : Bool = true, vm_mac : String? = nil, same_vlan : IpPool::VlanMatch = IpPool::VlanMatch.any) : IpPool::Address
        Hotdish.db.transaction { |conn| reserve_in(conn, host_id, vm_id, address, primary, vm_mac, same_vlan) }
      end

      def reserve_in(conn : DB::Connection, host_id : Int64, vm_id : Int64, address : String? = nil, primary : Bool = true, vm_mac : String? = nil, same_vlan : IpPool::VlanMatch = IpPool::VlanMatch.any) : IpPool::Address
        row_id, _ = pick(conn, host_id, address, vm_mac, same_vlan)
        AddressRepository.new.assign(conn, row_id, vm_id, primary)
      end

      def pick(conn : DB::Connection, host_id : Int64, address : String? = nil, vm_mac : String? = nil, same_vlan : IpPool::VlanMatch = IpPool::VlanMatch.any, exclude : Array(String) = [] of String) : {Int64, String?}
        if address && !address.strip.empty?
          if IPv6.family(address) == 6
            raise ValidationError.new("#{address.strip} is an IPv6 address. Pick it as the IPv6 address instead")
          end
          claim_specific(conn, host_id, IPv4.normalize(address), vm_mac, same_vlan)
        else
          claim_next(conn, host_id, vm_mac, same_vlan, exclude)
        end
      end

      private def claim_specific(conn : DB::Connection, host_id : Int64, address : String, vm_mac : String?, same_vlan : IpPool::VlanMatch) : {Int64, String?}
        found = conn.query_one?(
          "SELECT i.id, i.state, i.provider_mac, s.vlan FROM ips i JOIN subnets s ON s.id = i.subnet_id WHERE s.host_id = ? AND i.address = ?", host_id, address
        ) { |rs| {rs.read(Int64), rs.read(String), rs.read(String?), rs.read(Int64?).try(&.to_i32)} }
        raise ValidationError.new("#{address} isn't in any subnet on this host") unless found
        case found[1]
        when "free"
          unless same_vlan.allows?(found[3])
            raise ValidationError.new("#{address} is on #{AddressRepository.new.vlan_label(found[3])} but this VM's network card is on #{AddressRepository.new.vlan_label(same_vlan.vlan)}. Pick an address from a pool on the same VLAN")
          end
          provider = found[2]
          if vm_mac && provider && provider != vm_mac.downcase
            raise ValidationError.new("this address needs its own network card from your provider, so it can only be a VM's main address")
          end
          {found[0], provider}
        when "excluded" then raise ValidationError.new("#{address} is excluded from the pool")
        else                 raise ValidationError.new("#{address} is already in use")
        end
      end

      private def claim_next(conn : DB::Connection, host_id : Int64, vm_mac : String?, same_vlan : IpPool::VlanMatch, exclude : Array(String) = [] of String) : {Int64, String?}
        sql = "SELECT i.id, i.provider_mac FROM ips i JOIN subnets s ON s.id = i.subnet_id WHERE s.host_id = ? AND s.family = 4 AND i.state = 'free'"
        args = [host_id] of DB::Any
        unless exclude.empty?
          sql += " AND i.address NOT IN (#{exclude.map { "?" }.join(", ")})"
          exclude.each { |entry| args << entry }
        end
        if vm_mac
          sql += " AND (i.provider_mac IS NULL OR i.provider_mac = ?)"
          args << vm_mac.downcase
        end
        if same_vlan.strict?
          sql += " AND s.vlan IS ?"
          args << same_vlan.vlan.try(&.to_i64)
        end
        found = conn.query_one?("#{sql} ORDER BY s.id, i.position LIMIT 1", args: args) { |rs| {rs.read(Int64), rs.read(String?)} }
        return found if found
        if same_vlan.strict?
          raise PoolEmptyError.new("this host has no free addresses left on #{AddressRepository.new.vlan_label(same_vlan.vlan)}. Add more addresses to that pool first")
        end
        raise PoolEmptyError.new("this host has no free addresses in its IP pool. Add a subnet or free one up on the Network page")
      end
    end
  end
end
