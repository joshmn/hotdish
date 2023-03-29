require "json"
require "./errors"
require "./ipv4"

module Hotdish
  module VMs
    module IpPool
      MAX_HOSTS_PREFIX = 22
      MIN_HOSTS_PREFIX = 30

      record Subnet,
        id : Int64,
        host_id : Int64,
        cidr : String,
        gateway : String,
        dns : Array(String),
        excluded : Array(String),
        created_at : Int64 do
        include JSON::Serializable

        def self.from_rs(rs : DB::ResultSet) : Subnet
          new(rs.read(Int64), rs.read(Int64), rs.read(String), rs.read(String),
            Array(String).from_json(rs.read(String)), Array(String).from_json(rs.read(String)), rs.read(Int64))
        end

        def prefix : Int32
          IPv4::Cidr.parse(cidr).prefix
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
        dns : Array(String) do
        include JSON::Serializable

        def self.from_rs(rs : DB::ResultSet) : Address
          id = rs.read(Int64)
          subnet_id = rs.read(Int64)
          address = rs.read(String)
          state = rs.read(String)
          vm_id = rs.read(Int64?)
          cidr = rs.read(String)
          gateway = rs.read(String)
          dns = Array(String).from_json(rs.read(String))
          new(id, subnet_id, address, state, vm_id, IPv4::Cidr.parse(cidr).prefix, gateway, dns)
        end

        def free? : Bool
          state == "free"
        end
      end

      ADDRESS_SELECT = <<-SQL
        SELECT i.id, i.subnet_id, i.address, i.state, i.vm_id, s.cidr, s.gateway, s.dns
        FROM ips i JOIN subnets s ON s.id = i.subnet_id
        SQL

      def self.add_subnet(host_id : Int64, cidr : String, gateway : String, dns : Array(String), excluded : Array(String), actor : Audit::Actor) : Int64
        parsed = IPv4::Cidr.parse(cidr)
        if parsed.prefix < MAX_HOSTS_PREFIX
          raise ValidationError.new("#{parsed} is too big. The largest subnet is a /#{MAX_HOSTS_PREFIX}")
        end
        if parsed.prefix > MIN_HOSTS_PREFIX
          raise ValidationError.new("#{parsed} is too small. The smallest subnet is a /#{MIN_HOSTS_PREFIX}")
        end
        gateway_value = IPv4.parse(gateway)
        raise ValidationError.new("gateway #{gateway} isn't inside #{parsed}") unless parsed.contains?(gateway_value)
        dns_list = dns.map(&.strip).reject(&.empty?).map { |entry| IPv4.normalize(entry) }
        raise ValidationError.new("add at least one DNS server") if dns_list.empty?
        excluded_values = excluded.map(&.strip).reject(&.empty?).map do |entry|
          value = IPv4.parse(entry)
          raise ValidationError.new("excluded address #{entry} isn't inside #{parsed}") unless parsed.contains?(value)
          value
        end
        gateway_text = IPv4.format(gateway_value)
        excluded_text = excluded_values.map { |value| IPv4.format(value) }.uniq
        ensure_no_overlap(host_id, parsed)
        excluded_lookup = (excluded_values + [gateway_value]).to_set

        subnet_id = Hotdish.db.transaction do |conn|
          id = conn.exec(
            "INSERT INTO subnets (host_id, cidr, gateway, dns, excluded) VALUES (?, ?, ?, ?, ?)",
            host_id, parsed.to_s, gateway_text, dns_list.to_json, excluded_text.to_json
          ).last_insert_id
          parsed.hosts.each_with_index do |value, index|
            state = excluded_lookup.includes?(value) ? "excluded" : "free"
            conn.exec(
              "INSERT INTO ips (subnet_id, address, position, state) VALUES (?, ?, ?, ?)",
              id, IPv4.format(value), index + 1, state
            )
          end
          id
        end
        Audit.record("ip_pool.add_subnet", actor, parsed.to_s, {"host_id" => host_id.to_s, "gateway" => gateway_text})
        subnet_id
      end

      def self.subnets(host_id : Int64? = nil) : Array(Subnet)
        sql = "SELECT id, host_id, cidr, gateway, dns, excluded, created_at FROM subnets"
        if host_id
          Hotdish.db.reader.query_all("#{sql} WHERE host_id = ? ORDER BY id", host_id) { |rs| Subnet.from_rs(rs) }
        else
          Hotdish.db.reader.query_all("#{sql} ORDER BY id") { |rs| Subnet.from_rs(rs) }
        end
      end

      def self.find_subnet?(id : Int64) : Subnet?
        Hotdish.db.reader.query_one?("SELECT id, host_id, cidr, gateway, dns, excluded, created_at FROM subnets WHERE id = ?", id) { |rs| Subnet.from_rs(rs) }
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
      end

      def self.addresses(subnet_id : Int64) : Array(Address)
        Hotdish.db.reader.query_all("#{ADDRESS_SELECT} WHERE i.subnet_id = ? ORDER BY i.position", subnet_id) { |rs| Address.from_rs(rs) }
      end

      def self.address_for(vm_id : Int64) : Address?
        Hotdish.db.reader.query_one?(
          "#{ADDRESS_SELECT} WHERE i.vm_id = ? AND i.state IN ('used', 'reserved') ORDER BY i.state = 'reserved', i.id LIMIT 1", vm_id
        ) { |rs| Address.from_rs(rs) }
      end

      def self.reserved_for(vm_id : Int64) : Address?
        Hotdish.db.reader.query_one?(
          "#{ADDRESS_SELECT} WHERE i.vm_id = ? AND i.state = 'reserved' ORDER BY i.id LIMIT 1", vm_id
        ) { |rs| Address.from_rs(rs) }
      end

      def self.find_address?(host_id : Int64, address : String) : Address?
        normalized = IPv4.parse?(address).try { |value| IPv4.format(value) } || return nil
        Hotdish.db.reader.query_one?(
          "#{ADDRESS_SELECT} WHERE s.host_id = ? AND i.address = ?", host_id, normalized
        ) { |rs| Address.from_rs(rs) }
      end

      def self.reserve(host_id : Int64, vm_id : Int64, address : String? = nil) : Address
        Hotdish.db.transaction { |conn| reserve_in(conn, host_id, vm_id, address) }
      end

      def self.reserve_in(conn : DB::Connection, host_id : Int64, vm_id : Int64, address : String? = nil) : Address
        row_id = if address && !address.strip.empty?
                   claim_specific(conn, host_id, IPv4.normalize(address))
                 else
                   claim_next(conn, host_id)
                 end
        updated = conn.exec(
          "UPDATE ips SET state = 'reserved', vm_id = ?, updated_at = CAST(strftime('%s', 'now') AS INTEGER) WHERE id = ? AND state = 'free'", vm_id, row_id
        ).rows_affected
        raise PoolEmptyError.new("that address was just taken. Try again") unless updated == 1
        conn.query_one("#{ADDRESS_SELECT} WHERE i.id = ?", row_id) { |rs| Address.from_rs(rs) }
      end

      def self.mark_used(address_id : Int64) : Nil
        Hotdish.db.writer.exec("UPDATE ips SET state = 'used', updated_at = CAST(strftime('%s', 'now') AS INTEGER) WHERE id = ? AND vm_id IS NOT NULL", address_id)
      end

      def self.release(vm_id : Int64) : Nil
        Hotdish.db.writer.exec(RELEASE_VM_SQL, vm_id)
      end

      def self.release_in(conn : DB::Connection, vm_id : Int64) : Nil
        conn.exec(RELEASE_VM_SQL, vm_id)
      end

      def self.release_address(address_id : Int64) : Nil
        Hotdish.db.writer.exec(RELEASE_ADDRESS_SQL, address_id)
      end

      def self.complete_change(old_address_id : Int64, new_address_id : Int64, vm_id : Int64) : Nil
        Hotdish.db.transaction do |conn|
          conn.exec("#{RELEASE_ADDRESS_SQL} AND vm_id = ?", old_address_id, vm_id)
          conn.exec("UPDATE ips SET state = 'used', updated_at = CAST(strftime('%s', 'now') AS INTEGER) WHERE id = ? AND vm_id = ?", new_address_id, vm_id)
        end
      end

      def self.free_count(host_id : Int64) : Int32
        Hotdish.db.reader.scalar(
          "SELECT COUNT(*) FROM ips i JOIN subnets s ON s.id = i.subnet_id WHERE s.host_id = ? AND i.state = 'free'", host_id
        ).as(Int64).to_i32
      end

      RELEASE_VM_SQL = "UPDATE ips SET state = 'free', vm_id = NULL, updated_at = CAST(strftime('%s', 'now') AS INTEGER) WHERE vm_id = ? AND state IN ('reserved', 'used')"

      RELEASE_ADDRESS_SQL = "UPDATE ips SET state = 'free', vm_id = NULL, updated_at = CAST(strftime('%s', 'now') AS INTEGER) WHERE id = ? AND state IN ('reserved', 'used')"

      private def self.claim_specific(conn : DB::Connection, host_id : Int64, address : String) : Int64
        found = conn.query_one?(
          "SELECT i.id, i.state FROM ips i JOIN subnets s ON s.id = i.subnet_id WHERE s.host_id = ? AND i.address = ?", host_id, address
        ) { |rs| {rs.read(Int64), rs.read(String)} }
        raise ValidationError.new("#{address} isn't in any subnet on this host") unless found
        case found[1]
        when "free"     then found[0]
        when "excluded" then raise ValidationError.new("#{address} is excluded from the pool")
        else                 raise ValidationError.new("#{address} is already in use")
        end
      end

      private def self.claim_next(conn : DB::Connection, host_id : Int64) : Int64
        conn.query_one?(
          "SELECT i.id FROM ips i JOIN subnets s ON s.id = i.subnet_id WHERE s.host_id = ? AND i.state = 'free' ORDER BY s.id, i.position LIMIT 1",
          host_id, as: Int64
        ) || raise PoolEmptyError.new("the IP pool has no free addresses left for this host. add a subnet or free one up on the Network page")
      end

      private def self.ensure_no_overlap(host_id : Int64, parsed : IPv4::Cidr) : Nil
        subnets(host_id).each do |existing|
          other = IPv4::Cidr.parse(existing.cidr)
          if other.contains?(parsed.network) || parsed.contains?(other.network)
            raise ValidationError.new("#{parsed} overlaps #{existing.cidr}, which is already on this host")
          end
        end
      end
    end
  end
end
