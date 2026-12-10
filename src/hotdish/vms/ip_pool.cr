require "json"
require "./errors"
require "./ipv4"
require "./ipv6"
require "./vlans"

module Hotdish
  module VMs
    module IpPool
      MAX_HOSTS_PREFIX =   20
      MIN_HOSTS_PREFIX =   30
      MAX_LIST_SIZE    = 4096
      MAC_PATTERN      = /\A([0-9a-f]{2}:){5}[0-9a-f]{2}\z/i
      VLAN_RANGE       = 1..4094

      record Subnet,
        id : Int64,
        host_id : Int64,
        cidr : String,
        gateway : String,
        dns : Array(String),
        excluded : Array(String),
        created_at : Int64,
        kind : String = "block",
        prefix : Int32 = 24,
        on_link : Bool = false,
        vlan : Int32? = nil,
        family : Int32 = 4,
        routed : Bool = false do
        include JSON::Serializable

        COLUMNS = "id, host_id, cidr, gateway, dns, excluded, created_at, kind, COALESCE(prefix, 32), on_link, vlan, family, routed"

        def self.from_rs(rs : DB::ResultSet) : Subnet
          new(rs.read(Int64), rs.read(Int64), rs.read(String), rs.read(String),
            Array(String).from_json(rs.read(String)), Array(String).from_json(rs.read(String)), rs.read(Int64),
            rs.read(String), rs.read(Int64).to_i32, rs.read(Int64) == 1, rs.read(Int64?).try(&.to_i32),
            rs.read(Int64).to_i32, rs.read(Int64) == 1)
        end

        def list? : Bool
          kind == "list"
        end

        def ipv6? : Bool
          family == 6
        end
      end

      record Address,
        id : Int64,
        subnet_id : Int64,
        address : String,
        state : String,
        vm_id : Int64?,
        prefix : Int32,
        gateway : String,
        dns : Array(String),
        on_link : Bool = false,
        provider_mac : String? = nil,
        is_primary : Bool = false,
        vlan : Int32? = nil,
        family : Int32 = 4,
        routed : Bool = false do
        include JSON::Serializable

        def self.from_rs(rs : DB::ResultSet) : Address
          id = rs.read(Int64)
          subnet_id = rs.read(Int64)
          address = rs.read(String)
          state = rs.read(String)
          vm_id = rs.read(Int64?)
          prefix = rs.read(Int64).to_i32
          gateway = rs.read(String)
          dns = Array(String).from_json(rs.read(String))
          on_link = rs.read(Int64) == 1
          provider_mac = rs.read(String?)
          primary = rs.read(Int64) == 1
          vlan = rs.read(Int64?).try(&.to_i32)
          family = rs.read(Int64).to_i32
          routed = rs.read(Int64) == 1
          prefix = 128 if family == 6 && routed
          new(id, subnet_id, address, state, vm_id, prefix, gateway, dns, on_link, provider_mac, primary, vlan, family, routed)
        end

        def free? : Bool
          state == "free"
        end

        def ipv6? : Bool
          family == 6
        end

        def to_spec : HostTypes::AddressSpec
          HostTypes::AddressSpec.new(address, prefix, gateway, dns, on_link, routed)
        end
      end

      record ParsedInput, blocks : Array(IPv4::Cidr), addresses : Array(UInt32)

      record VlanMatch, strict : Bool, vlan : Int32? do
        def self.any : VlanMatch
          new(false, nil)
        end

        def self.only(vlan : Int32?) : VlanMatch
          new(true, vlan)
        end

        def strict? : Bool
          strict
        end

        def allows?(other : Int32?) : Bool
          !strict || other == vlan
        end
      end

      ADDRESS_SELECT = <<-SQL
        SELECT i.id, i.subnet_id, i.address, i.state, i.vm_id, COALESCE(s.prefix, 32), s.gateway, s.dns, s.on_link, i.provider_mac, i.is_primary, s.vlan, s.family, s.routed
        FROM ips i JOIN subnets s ON s.id = i.subnet_id
        SQL

      RELEASE_VM_SQL = "UPDATE ips SET state = 'free', vm_id = NULL, is_primary = 0, updated_at = unixepoch() WHERE vm_id = ? AND state IN ('reserved', 'used')"

      RELEASE_ADDRESS_SQL = "UPDATE ips SET state = 'free', vm_id = NULL, is_primary = 0, updated_at = unixepoch() WHERE id = ? AND state IN ('reserved', 'used')"

      DROP_FREE_V6_SQL = "DELETE FROM ips WHERE state = 'free' AND subnet_id IN (SELECT id FROM subnets WHERE family = 6)"

      def self.add_subnet(host_id : Int64, cidr : String, gateway : String, dns : Array(String), excluded : Array(String), actor : Audit::Actor, vlan : Int32? = nil) : Int64
        check_vlan!(vlan)
        parsed = IPv4::Cidr.parse(cidr)
        if parsed.prefix < MAX_HOSTS_PREFIX
          raise ValidationError.new("#{parsed} is too big. The largest subnet is a /#{MAX_HOSTS_PREFIX}")
        end
        if parsed.prefix > MIN_HOSTS_PREFIX
          raise ValidationError.new("#{parsed} is too small. The smallest subnet is a /#{MIN_HOSTS_PREFIX}")
        end
        gateway_value = IPv4.parse?(gateway) || raise ValidationError.new("the gateway isn't a valid IP address")
        raise ValidationError.new("gateway #{gateway} isn't inside #{parsed}") unless parsed.contains?(gateway_value)
        dns_list = parse_dns(dns)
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
            ensure_free_of_other_pools(conn, host_id, parsed.hosts)
            insert_pool(conn, host_id, parsed.to_s, "block", parsed.prefix, false, gateway_text, dns_list, excluded_text,
              parsed.hosts, excluded_lookup, {} of UInt32 => String, vlan)
          end
        rescue error : SQLite3::Exception
          raise ValidationError.new("this host already has #{parsed}") if VMs.unique_violation?(error)
          raise error
        end
        Audit.record("ip_pool.add_subnet", actor, parsed.to_s, vlan_details({"host_id" => host_id.to_s, "gateway" => gateway_text}, vlan))
        subnet_id
      end

      def self.add_addresses(host_id : Int64, input : String, gateway : String, dns : Array(String), provider_macs : Hash(String, String), actor : Audit::Actor, vlan : Int32? = nil) : Int64
        check_vlan!(vlan)
        gateway_value = IPv4.parse?(gateway) || raise ValidationError.new("the gateway isn't a valid IP address")
        dns_list = parse_dns(dns)
        parsed = parse_input(input)
        gateway_text = IPv4.format(gateway_value)
        macs = normalize_macs(provider_macs)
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
          prefix, on_link = derive_prefix(parsed.addresses, gateway_value)
          groups << {list_label(parsed.addresses), "list", prefix, on_link, parsed.addresses}
        end

        ids = begin
          Hotdish.db.transaction do |conn|
            ensure_free_of_other_pools(conn, host_id, groups.flat_map(&.[4]))
            groups.map do |label, kind, prefix, on_link, addresses|
              insert_pool(conn, host_id, label, kind, prefix, on_link, gateway_text, dns_list, [] of String, addresses, [gateway_value].to_set, macs, vlan)
            end
          end
        rescue error : SQLite3::Exception
          raise ValidationError.new("this host already has one of those pools") if VMs.unique_violation?(error)
          raise error
        end
        groups.each_with_index do |group, index|
          Audit.record("ip_pool.add_addresses", actor, group[0], vlan_details({"host_id" => host_id.to_s, "gateway" => gateway_text, "subnet_id" => ids[index].to_s}, vlan))
        end
        ids.first
      end

      def self.parse_input(input : String) : ParsedInput
        text = input.gsub(/\s*-\s*/, "-")
        tokens = text.split(/[\s,;]+/).reject(&.empty?)
        raise ValidationError.new("enter at least one address") if tokens.empty?
        blocks = [] of IPv4::Cidr
        loose = Set(UInt32).new
        tokens.each do |token|
          if token.includes?('/')
            blocks << parse_block(token)
          elsif token.includes?('-')
            parse_range(token).each { |value| loose << value }
          else
            value = IPv4.parse?(token) || raise junk(token)
            loose << value
          end
        end
        blocks.each_with_index do |block, index|
          blocks[(index + 1)..].each do |other|
            if block.contains?(other.network) || other.contains?(block.network)
              raise ValidationError.new("#{block} and #{other} overlap")
            end
          end
          if inside = loose.find { |value| block.contains?(value) }
            raise ValidationError.new("#{IPv4.format(inside)} is already part of #{block}, which you also entered")
          end
        end
        addresses = loose.to_a.sort!
        raise ValidationError.new("a pool can hold at most #{MAX_LIST_SIZE} addresses") if addresses.size > MAX_LIST_SIZE
        ParsedInput.new(blocks, addresses)
      end

      def self.derive_prefix(addresses : Array(UInt32), gateway : UInt32) : {Int32, Bool}
        members = addresses + [gateway]
        low = members.min
        high = members.max
        prefix = 32
        while prefix > 0 && (low & IPv4.mask(prefix)) != (high & IPv4.mask(prefix))
          prefix -= 1
        end
        if prefix >= 24
          {prefix, false}
        else
          {32, true}
        end
      end

      def self.subnets(host_id : Int64? = nil) : Array(Subnet)
        sql = "SELECT #{Subnet::COLUMNS} FROM subnets"
        if host_id
          Hotdish.db.reader.query_all("#{sql} WHERE host_id = ? ORDER BY id", host_id) { |rs| Subnet.from_rs(rs) }
        else
          Hotdish.db.reader.query_all("#{sql} ORDER BY id") { |rs| Subnet.from_rs(rs) }
        end
      end

      def self.find_subnet?(id : Int64) : Subnet?
        Hotdish.db.reader.query_one?("SELECT #{Subnet::COLUMNS} FROM subnets WHERE id = ?", id) { |rs| Subnet.from_rs(rs) }
      end

      def self.remove_subnet(id : Int64, actor : Audit::Actor) : Nil
        subnet = find_subnet?(id) || raise NotFoundError.new("that subnet is gone")
        Hotdish.db.transaction do |conn|
          in_use = conn.scalar("SELECT COUNT(*) FROM ips WHERE subnet_id = ? AND state IN ('reserved', 'used')", id).as(Int64)
          if in_use > 0
            raise Error.new("#{subnet.cidr} still has #{in_use} address#{in_use == 1 ? "" : "es"} in use, so it can't be removed")
          end
          conn.exec("DELETE FROM subnets WHERE id = ?", id)
        end
        Audit.record("ip_pool.remove_subnet", actor, subnet.cidr, {"host_id" => subnet.host_id.to_s})
        Vlans.cleanup_unused(subnet.host_id, actor)
      end

      def self.remove_address(address_id : Int64, actor : Audit::Actor) : Nil
        target = Hotdish.db.reader.query_one?("#{ADDRESS_SELECT} WHERE i.id = ?", address_id) { |rs| Address.from_rs(rs) }
        raise NotFoundError.new("that address is gone") unless target
        host_id = Hotdish.db.reader.query_one("SELECT host_id FROM subnets WHERE id = ?", target.subnet_id, as: Int64)
        Hotdish.db.transaction do |conn|
          current = conn.query_one?("SELECT state FROM ips WHERE id = ?", address_id, as: String)
          raise NotFoundError.new("that address is gone") unless current
          if current == "used" || current == "reserved"
            raise Error.new("#{target.address} is in use by a VM, so it can't be removed")
          end
          conn.exec("DELETE FROM ips WHERE id = ?", address_id)
          remaining = conn.scalar("SELECT COUNT(*) FROM ips WHERE subnet_id = ?", target.subnet_id).as(Int64)
          conn.exec("DELETE FROM subnets WHERE id = ?", target.subnet_id) if remaining == 0
        end
        Audit.record("ip_pool.remove_address", actor, target.address, {"host_id" => host_id.to_s})
        Vlans.cleanup_unused(host_id, actor)
      end

      def self.addresses(subnet_id : Int64) : Array(Address)
        Hotdish.db.reader.query_all("#{ADDRESS_SELECT} WHERE i.subnet_id = ? ORDER BY i.position", subnet_id) { |rs| Address.from_rs(rs) }
      end

      def self.addresses_for(vm_id : Int64) : Array(Address)
        Hotdish.db.reader.query_all(
          "#{ADDRESS_SELECT} WHERE i.vm_id = ? AND i.state IN ('used', 'reserved') ORDER BY i.is_primary DESC, i.id", vm_id
        ) { |rs| Address.from_rs(rs) }
      end

      def self.address_for(vm_id : Int64) : Address?
        Hotdish.db.reader.query_one?(
          "#{ADDRESS_SELECT} WHERE i.vm_id = ? AND i.state IN ('used', 'reserved') ORDER BY i.is_primary DESC, i.state = 'reserved', i.id LIMIT 1", vm_id
        ) { |rs| Address.from_rs(rs) }
      end

      def self.find_by_id?(id : Int64) : Address?
        Hotdish.db.reader.query_one?("#{ADDRESS_SELECT} WHERE i.id = ?", id) { |rs| Address.from_rs(rs) }
      end

      def self.reserved_for(vm_id : Int64) : Address?
        Hotdish.db.reader.query_one?(
          "#{ADDRESS_SELECT} WHERE i.vm_id = ? AND i.state = 'reserved' ORDER BY i.id LIMIT 1", vm_id
        ) { |rs| Address.from_rs(rs) }
      end

      def self.find_address?(host_id : Int64, address : String) : Address?
        normalized = IPv6.normalize_any(address) || return nil
        Hotdish.db.reader.query_one?(
          "#{ADDRESS_SELECT} WHERE s.host_id = ? AND i.address = ?", host_id, normalized
        ) { |rs| Address.from_rs(rs) }
      end

      def self.reserve(host_id : Int64, vm_id : Int64, address : String? = nil, primary : Bool = true, vm_mac : String? = nil, same_vlan : VlanMatch = VlanMatch.any) : Address
        Hotdish.db.transaction { |conn| reserve_in(conn, host_id, vm_id, address, primary, vm_mac, same_vlan) }
      end

      def self.reserve_in(conn : DB::Connection, host_id : Int64, vm_id : Int64, address : String? = nil, primary : Bool = true, vm_mac : String? = nil, same_vlan : VlanMatch = VlanMatch.any) : Address
        row_id, _ = pick(conn, host_id, address, vm_mac, same_vlan)
        assign(conn, row_id, vm_id, primary)
      end

      def self.pick(conn : DB::Connection, host_id : Int64, address : String? = nil, vm_mac : String? = nil, same_vlan : VlanMatch = VlanMatch.any, exclude : Array(String) = [] of String) : {Int64, String?}
        if address && !address.strip.empty?
          if IPv6.family(address) == 6
            raise ValidationError.new("#{address.strip} is an IPv6 address. Pick it as the IPv6 address instead")
          end
          claim_specific(conn, host_id, IPv4.normalize(address), vm_mac, same_vlan)
        else
          claim_next(conn, host_id, vm_mac, same_vlan, exclude)
        end
      end

      def self.parse_vlan(value : String?) : Int32?
        text = (value || "").strip.downcase.lchop("vlan").strip
        return nil if text.empty?
        number = text.to_i?
        raise ValidationError.new("a VLAN ID is a number from 1 to 4094") unless number && VLAN_RANGE.includes?(number)
        number
      end

      def self.vlan_match_for(vm_id : Int64) : VlanMatch
        current = address_for(vm_id)
        current ? VlanMatch.only(current.vlan) : VlanMatch.any
      end

      def self.vlan_label(vlan : Int32?) : String
        vlan ? "VLAN #{vlan}" : "no VLAN"
      end

      def self.assign(conn : DB::Connection, row_id : Int64, vm_id : Int64, primary : Bool) : Address
        updated = conn.exec(
          "UPDATE ips SET state = 'reserved', vm_id = ?, is_primary = ?, updated_at = unixepoch() WHERE id = ? AND state = 'free'",
          vm_id, primary ? 1 : 0, row_id
        ).rows_affected
        raise PoolEmptyError.new("that address was just taken. Try again") unless updated == 1
        conn.query_one("#{ADDRESS_SELECT} WHERE i.id = ?", row_id) { |rs| Address.from_rs(rs) }
      end

      def self.mark_used(address_id : Int64) : Nil
        Hotdish.db.writer.exec("UPDATE ips SET state = 'used', updated_at = unixepoch() WHERE id = ? AND vm_id IS NOT NULL", address_id)
      end

      def self.release(vm_id : Int64) : Nil
        Hotdish.db.transaction { |conn| release_in(conn, vm_id) }
      end

      def self.release_in(conn : DB::Connection, vm_id : Int64) : Nil
        conn.exec(RELEASE_VM_SQL, vm_id)
        conn.exec(DROP_FREE_V6_SQL)
      end

      def self.release_address(address_id : Int64) : Nil
        Hotdish.db.transaction do |conn|
          conn.exec(RELEASE_ADDRESS_SQL, address_id)
          conn.exec(DROP_FREE_V6_SQL)
        end
      end

      def self.complete_change(old_address_id : Int64, new_address_id : Int64, vm_id : Int64) : Nil
        Hotdish.db.transaction do |conn|
          primary = conn.query_one?("SELECT is_primary FROM ips WHERE id = ? AND vm_id = ?", old_address_id, vm_id, as: Int64) || 1_i64
          conn.exec("#{RELEASE_ADDRESS_SQL} AND vm_id = ?", old_address_id, vm_id)
          conn.exec("UPDATE ips SET state = 'used', is_primary = ?, updated_at = unixepoch() WHERE id = ? AND vm_id = ?", primary, new_address_id, vm_id)
          conn.exec(DROP_FREE_V6_SQL)
        end
      end

      def self.free_count(host_id : Int64) : Int32
        Hotdish.db.reader.scalar(
          "SELECT COUNT(*) FROM ips i JOIN subnets s ON s.id = i.subnet_id WHERE s.host_id = ? AND s.family = 4 AND i.state = 'free'", host_id
        ).as(Int64).to_i32
      end

      def self.free_extra_count(host_id : Int64, same_vlan : VlanMatch, vm_mac : String?) : Int32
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

      def self.release_reserved_on(conn : DB::Connection, host_id : Int64, vm_id : Int64) : Nil
        conn.exec(
          "UPDATE ips SET state = 'free', vm_id = NULL, is_primary = 0, updated_at = unixepoch() WHERE vm_id = ? AND state = 'reserved' AND subnet_id IN (SELECT id FROM subnets WHERE host_id = ?)",
          vm_id, host_id
        )
        conn.exec(DROP_FREE_V6_SQL)
      end

      def self.lead_for(vm_id : Int64, family : Int32) : Address?
        addresses_for(vm_id).find { |entry| entry.family == family }
      end

      private def self.insert_pool(conn : DB::Connection, host_id : Int64, label : String, kind : String, prefix : Int32, on_link : Bool, gateway : String,
                                   dns : Array(String), excluded : Array(String), addresses : Array(UInt32), excluded_lookup : Set(UInt32), macs : Hash(UInt32, String),
                                   vlan : Int32?) : Int64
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

      private def self.ensure_free_of_other_pools(conn : DB::Connection, host_id : Int64, addresses : Array(UInt32)) : Nil
        existing = conn.query_all(
          "SELECT i.address FROM ips i JOIN subnets s ON s.id = i.subnet_id WHERE s.host_id = ?", host_id, as: String
        ).to_set
        addresses.each do |value|
          text = IPv4.format(value)
          raise ValidationError.new("#{text} is already in another pool") if existing.includes?(text)
        end
      end

      private def self.check_vlan!(vlan : Int32?) : Nil
        return unless vlan
        raise ValidationError.new("a VLAN ID is a number from 1 to 4094") unless VLAN_RANGE.includes?(vlan)
      end

      private def self.vlan_details(details : Hash(String, String), vlan : Int32?) : Hash(String, String)
        vlan ? details.merge({"vlan" => vlan.to_s}) : details
      end

      private def self.parse_dns(dns : Array(String)) : Array(String)
        list = dns.flat_map { |entry| entry.split(/[\s,]+/) }.map(&.strip).reject(&.empty?).map do |entry|
          IPv4.parse?(entry).try { |value| IPv4.format(value) } || raise ValidationError.new("#{entry} isn't a valid DNS server address")
        end
        raise ValidationError.new("add at least one DNS server") if list.empty?
        list
      end

      private def self.normalize_macs(provider_macs : Hash(String, String)) : Hash(UInt32, String)
        result = {} of UInt32 => String
        provider_macs.each do |address, mac|
          value = IPv4.parse?(address) || raise ValidationError.new("#{address.strip.inspect} isn't an IP address, so it can't have a MAC address")
          text = mac.strip
          next if text.empty?
          raise ValidationError.new("#{text} doesn't look like a MAC address. Use the form 00:16:3e:aa:bb:cc") unless text.matches?(MAC_PATTERN)
          result[value] = text.downcase
        end
        result
      end

      private def self.parse_block(token : String) : IPv4::Cidr
        block = begin
          IPv4::Cidr.parse(token)
        rescue ValidationError
          raise ValidationError.new("#{token.inspect} isn't a block like 1.2.3.0/28")
        end
        if block.prefix < MAX_HOSTS_PREFIX
          raise ValidationError.new("#{block} is too big. A block can be at most a /#{MAX_HOSTS_PREFIX}")
        end
        block
      end

      private def self.parse_range(token : String) : Array(UInt32)
        left, _, right = token.partition('-')
        first = IPv4.parse?(left) || raise junk(token)
        last = if right.matches?(/\A\d{1,3}\z/)
                 octet = right.to_i
                 raise junk(token) if octet > 255
                 (first & 0xffffff00_u32) | octet.to_u32
               else
                 IPv4.parse?(right) || raise junk(token)
               end
        raise ValidationError.new("#{token} goes backwards. Put the lower address first") if last < first
        if last - first + 1 > MAX_LIST_SIZE
          raise ValidationError.new("#{token} is more than #{MAX_LIST_SIZE} addresses. Split it up")
        end
        (first..last).to_a
      end

      private def self.junk(token : String) : ValidationError
        ValidationError.new("#{token.inspect} isn't an IP address, a range like 1.2.3.10-20, or a block like 1.2.3.0/28")
      end

      private def self.list_label(addresses : Array(UInt32)) : String
        return IPv4.format(addresses.first) if addresses.size == 1
        "#{IPv4.format(addresses.first)} to #{IPv4.format(addresses.last)} (#{addresses.size} addresses)"
      end

      private def self.claim_specific(conn : DB::Connection, host_id : Int64, address : String, vm_mac : String?, same_vlan : VlanMatch) : {Int64, String?}
        found = conn.query_one?(
          "SELECT i.id, i.state, i.provider_mac, s.vlan FROM ips i JOIN subnets s ON s.id = i.subnet_id WHERE s.host_id = ? AND i.address = ?", host_id, address
        ) { |rs| {rs.read(Int64), rs.read(String), rs.read(String?), rs.read(Int64?).try(&.to_i32)} }
        raise ValidationError.new("#{address} isn't in any subnet on this host") unless found
        case found[1]
        when "free"
          unless same_vlan.allows?(found[3])
            raise ValidationError.new("#{address} is on #{vlan_label(found[3])} but this VM's network card is on #{vlan_label(same_vlan.vlan)}. Pick an address from a pool on the same VLAN")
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

      private def self.claim_next(conn : DB::Connection, host_id : Int64, vm_mac : String?, same_vlan : VlanMatch, exclude : Array(String) = [] of String) : {Int64, String?}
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
          raise PoolEmptyError.new("this host has no free addresses left on #{vlan_label(same_vlan.vlan)}. Add more addresses to that pool first")
        end
        raise PoolEmptyError.new("this host has no free addresses in its IP pool. Add a subnet or free one up on the Network page")
      end

      def self.remove_address(host_id : Int64, host_name : String, address_id : Int64?, actor : Hotdish::Audit::Actor) : Nil
        id = address_id || raise Hotdish::VMs::ValidationError.new("that isn't a valid address id")
        owned = Hotdish.db.reader.query_one?("SELECT COUNT(*) FROM ips i JOIN subnets s ON s.id = i.subnet_id WHERE i.id = ? AND s.host_id = ?", id, host_id, as: Int64) || 0_i64
        raise Hotdish::VMs::NotFoundError.new("that address isn't on #{host_name}") if owned == 0
        Hotdish::VMs::IpPool.remove_address(id, actor)
      end
    end
  end
end

require "./ip_pool_v6"
