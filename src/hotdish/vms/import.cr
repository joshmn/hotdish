require "./errors"
require "./vm"
require "./ip_pool"
require "./ipv4"
require "./images"
require "./names"
require "./service"
require "./drift"
require "./moving"
require "../os_profiles"
require "../hosts"
require "../settings"
require "../audit"

module Hotdish
  module VMs
    module Import
      RHEL_FAMILIES = Set{"almalinux", "rocky", "rhel", "centos", "fedora"}

      record Candidate,
        look : HostTypes::ImportLook,
        mac : String?,
        addresses : Array(String),
        profile : OsProfiles::Profile?,
        image : Image?,
        blockers : Array(String),
        notes : Array(String) do
        def name : String
          look.info.name
        end

        def ready? : Bool
          blockers.empty?
        end

        def bare_addresses : Array(String)
          addresses.map { |entry| IPv4.strip_prefix(entry) }
        end

        def copied_disks : Array(HostTypes::ImportDisk)
          look.disks.reject(&.in_place)
        end

        def disk_bytes : Int64
          look.disks.sum(0_i64, &.bytes)
        end
      end

      record Pool, cidr : String?, addresses : Array(String), gateway : String, excluded : Array(String) do
        def label : String
          cidr || addresses.join(", ")
        end
      end

      record Survey, host_id : Int64, candidates : Array(Candidate), pools : Array(Pool), notes : Array(String) do
        def ready : Array(Candidate)
          candidates.select(&.ready?)
        end
      end

      record Ignored, host_id : Int64, uuid : String, name : String, ignored_by : String, created_at : Int64

      def self.survey(host_id : Int64) : Survey
        host = Hosts.get?(host_id) || raise ValidationError.new("host #{host_id} isn't connected")
        names = outside_names(host)
        result = host.import_survey(names)
        bridge = Service.bridge_for(host)
        candidates = result.looks.map { |look| candidate(host, look, bridge) }
        Survey.new(host.id, candidates, pools(host.id, candidates, candidates.select(&.ready?).map(&.name)), result.notes)
      end

      def self.pools(host_id : Int64, candidates : Array(Candidate), picked : Array(String)) : Array(Pool)
        left_out = candidates.reject { |candidate| picked.includes?(candidate.name) }.flat_map(&.bare_addresses)
        host_address = Hotdish.db.reader.query_one?("SELECT address FROM hosts WHERE id = ?", host_id, as: String?)
        blocks = {} of String => Pool
        singles = {} of String => Array(String)
        candidates.select { |candidate| picked.includes?(candidate.name) }.each do |candidate|
          gateway = candidate.look.gateway || next
          candidate.addresses.each do |entry|
            bare = IPv4.strip_prefix(entry)
            next if IpPool.find_address?(host_id, bare)
            prefix = entry.partition('/')[2].to_i? || 32
            if prefix >= IpPool::MAX_HOSTS_PREFIX && prefix <= IpPool::MIN_HOSTS_PREFIX
              cidr = IPv4::Cidr.parse("#{bare}/#{prefix}")
              key = "#{IPv4.format(cidr.network)}/#{prefix}"
              next if blocks.has_key?(key)
              taken = (left_out + [host_address].compact).select { |other| (value = IPv4.parse?(other)) && cidr.contains?(value) }
              blocks[key] = Pool.new(key, [] of String, gateway, taken.uniq!.sort!)
            else
              (singles[gateway] ||= [] of String) << bare
            end
          end
        end
        blocks.values + singles.map { |gateway, list| Pool.new(nil, list.uniq, gateway, [] of String) }
      end

      def self.add_pools(host_id : Int64, pools : Array(Pool), actor : Audit::Actor) : Array(Int64)
        dns = Settings.string("vm.dns").split(',').map(&.strip).reject(&.empty?)
        before = subnet_ids(host_id)
        begin
          pools.each do |pool|
            if cidr = pool.cidr
              IpPool.add_subnet(host_id, cidr, pool.gateway, dns, pool.excluded, actor)
            else
              IpPool.add_addresses(host_id, pool.addresses.join(" "), pool.gateway, dns, {} of String => String, actor)
            end
          end
        rescue error
          drop_unused_pools(subnet_ids(host_id) - before, actor)
          raise error
        end
        subnet_ids(host_id) - before
      end

      def self.drop_unused_pools(ids : Array(Int64), actor : Audit::Actor) : Array(String)
        ids.compact_map do |id|
          subnet = IpPool.find_subnet?(id) || next
          in_use = Hotdish.db.reader.query_one("SELECT COUNT(*) FROM ips WHERE subnet_id = ? AND state IN ('reserved', 'used')", id, as: Int64)
          next unless in_use == 0
          IpPool.remove_subnet(id, actor)
          subnet.cidr
        rescue error : Error
          Log.warn { "couldn't remove the address pool #{id} an import added: #{error.message}" }
          nil
        end
      end

      private def self.subnet_ids(host_id : Int64) : Array(Int64)
        Hotdish.db.reader.query_all("SELECT id FROM subnets WHERE host_id = ?", host_id, as: Int64)
      end

      def self.outside_names(host : Host) : Array(String)
        known = Repo.for_host(host.id).map(&.name).to_set
        skipped = ignored_uuids(host.id)
        host.list_domains.reject do |domain|
          known.includes?(domain.name) || skipped.includes?(domain.uuid) || Backups::DrillLeftovers.active?(host.id, domain.name) || Moving.arriving?(host.id, domain.name)
        end.map(&.name).sort!
      end

      def self.ignored_uuids(host_id : Int64) : Set(String)
        Hotdish.db.reader.query_all("SELECT uuid FROM ignored_domains WHERE host_id = ?", host_id, as: String).to_set
      end

      def self.ignored(host_id : Int64? = nil) : Array(Ignored)
        sql = "SELECT host_id, uuid, name, ignored_by, created_at FROM ignored_domains"
        rows = ->(rs : DB::ResultSet) { Ignored.new(rs.read(Int64), rs.read(String), rs.read(String), rs.read(String), rs.read(Int64)) }
        return Hotdish.db.reader.query_all("#{sql} ORDER BY name", &rows) unless host_id
        Hotdish.db.reader.query_all("#{sql} WHERE host_id = ? ORDER BY name", host_id, &rows)
      end

      def self.ignore(host_id : Int64, name : String, actor : Audit::Actor) : Nil
        host = Hosts.get?(host_id) || raise ValidationError.new("host #{host_id} isn't connected")
        info = host.domain(name) || raise NotFoundError.new("#{host.name} has no VM named #{name}")
        raise ValidationError.new("Hot Dish already manages #{name}") if Repo.for_host(host.id).map(&.name).includes?(name)
        Hotdish.db.writer.exec("INSERT OR IGNORE INTO ignored_domains (host_id, uuid, name, ignored_by) VALUES (?, ?, ?, ?)", host.id, info.uuid, name, actor.name)
        Audit.record("vm.import.ignore", actor, name, {"host" => host.name, "uuid" => info.uuid})
      end

      def self.unignore(host_id : Int64, uuid : String, actor : Audit::Actor) : Nil
        name = Hotdish.db.reader.query_one?("SELECT name FROM ignored_domains WHERE host_id = ? AND uuid = ?", host_id, uuid, as: String)
        raise NotFoundError.new("that VM isn't being left alone") unless name
        Hotdish.db.writer.exec("DELETE FROM ignored_domains WHERE host_id = ? AND uuid = ?", host_id, uuid)
        Audit.record("vm.import.unignore", actor, name, {"uuid" => uuid})
      end

      private def self.candidate(host : Host, look : HostTypes::ImportLook, bridge : String) : Candidate
        blockers = [] of String
        notes = look.notes.dup
        name = look.info.name
        blockers << "rename it in libvirt first. Names use lowercase letters, numbers and hyphens, and start with a letter" unless name.matches?(Service::NAME_PATTERN)
        nic = look.nics.find { |entry| entry.bridge == bridge }
        blockers << "it isn't on #{bridge}, the bridge Hot Dish uses on #{host.name}" unless nic
        notes << "it has #{look.nics.size - 1} more network #{look.nics.size == 2 ? "card" : "cards"}, which #{look.nics.size == 2 ? "stays" : "stay"} as they are" if look.nics.size > 1
        if look.info.state.up?
          blockers << "install qemu-guest-agent inside it and start it, then look again" unless look.agent
        else
          blockers << "it's off. Start it so Hot Dish can look inside, then look again"
        end
        blockers << "delete its snapshots with virsh first, they can't come along" unless look.snapshots.empty?
        blockers << "Hot Dish couldn't find its disks" if look.disks.empty? || look.disks.any? { |disk| disk.bytes <= 0 }
        profile = profile_for(look)
        image = profile.try { |found| Images.for_os_any?(found.id, Images.arch_for(host)) }
        if look.agent && profile.nil?
          blockers << "Hot Dish can't manage #{look.os_name || "its operating system"}"
        elsif profile && image.nil?
          blockers << "add #{profile.label} to the Library first"
        end
        addresses = addresses_for(look, nic)
        blockers << "Hot Dish couldn't find an IPv4 address on its main card" if look.agent && nic && addresses.empty?
        notes << "its IPv6 addresses keep working, but Hot Dish won't list them" if ipv6?(look, nic)
        blockers.concat(address_blockers(host, look, addresses))
        Candidate.new(look, nic.try(&.mac), addresses, profile, image, blockers, notes)
      end

      private def self.address_blockers(host : Host, look : HostTypes::ImportLook, addresses : Array(String)) : Array(String)
        blockers = [] of String
        unknown = false
        addresses.each do |entry|
          bare = IPv4.strip_prefix(entry)
          found = IpPool.find_address?(host.id, bare)
          unknown = true unless found
          next unless found && found.vm_id && found.state.in?("used", "reserved")
          owner = found.vm_id.try { |id| Repo.find?(id).try(&.name) } || "another VM"
          blockers << "#{bare} is already #{owner}'s address"
        end
        blockers << "Hot Dish couldn't find its gateway" if unknown && look.gateway.nil?
        blockers
      end

      private def self.profile_for(look : HostTypes::ImportLook) : OsProfiles::Profile?
        family = look.os_id || return
        version = look.os_version || return
        version = version.partition('.')[0] if RHEL_FAMILIES.includes?(family)
        OsProfiles.for_family?(family, version)
      end

      private def self.addresses_for(look : HostTypes::ImportLook, nic : HostTypes::ImportNic?) : Array(String)
        return [] of String unless nic
        look.interfaces.select { |interface| interface.mac.try(&.downcase) == nic.mac }.flat_map(&.addresses).select { |entry| IPv4.parse?(IPv4.strip_prefix(entry)) }
      end

      private def self.ipv6?(look : HostTypes::ImportLook, nic : HostTypes::ImportNic?) : Bool
        return false unless nic
        look.interfaces.any? { |interface| interface.mac.try(&.downcase) == nic.mac && interface.addresses.any?(&.includes?(':')) }
      end
    end
  end
end
