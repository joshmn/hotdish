require "./repository"
require "./errors"
require "./vm"
require "./ip_pool"
require "./images"
require "./service"
require "./import"
require "../backups/drill_leftovers"

module Hotdish
  module VMs
    module Drift
      record OrphanIp, address : String, state : String, subnet : String do
        include JSON::Serializable
      end

      record IpMismatch, vm_name : String, expected : String, actual : Array(String) do
        include JSON::Serializable
      end

      record Report,
        host_id : Int64,
        unknown_domains : Array(HostTypes::DomainInfo),
        orphan_ips : Array(OrphanIp),
        ip_mismatches : Array(IpMismatch),
        missing_domains : Array(String) do
        include JSON::Serializable

        def empty? : Bool
          unknown_domains.empty? && orphan_ips.empty? && ip_mismatches.empty? && missing_domains.empty?
        end

        def summary : String
          parts = [] of String
          parts << "#{unknown_domains.size} unknown domain#{unknown_domains.size == 1 ? "" : "s"}" unless unknown_domains.empty?
          parts << "#{orphan_ips.size} orphan address#{orphan_ips.size == 1 ? "" : "es"}" unless orphan_ips.empty?
          parts << "#{ip_mismatches.size} address mismatch#{ip_mismatches.size == 1 ? "" : "es"}" unless ip_mismatches.empty?
          parts << "#{missing_domains.size} missing domain#{missing_domains.size == 1 ? "" : "s"}" unless missing_domains.empty?
          parts.join(", ")
        end
      end

      def self.report(host_id : Int64) : Report
        host = Hosts.get(host_id)
        domains = host.list_domains
        known = Repo.for_host(host_id)
        known_names = known.map(&.name).to_set
        domain_names = domains.map(&.name).to_set

        ignored = Import.ignored_uuids(host_id)
        unknown = domains.reject { |domain| known_names.includes?(domain.name) || ignored.includes?(domain.uuid) || Backups::DrillLeftovers.active?(host_id, domain.name) || Moving.arriving?(host_id, domain.name) }
        missing = known.select { |vm| vm.ready? && !domain_names.includes?(vm.name) }.map(&.name)
        Report.new(host_id, unknown, orphan_ips(host_id), ip_mismatches(host, known, domains), missing)
      end

      def self.adopt(name : String, host_id : Int64, actor : Audit::Actor) : VM
        vm_id = begin
          adopt_checked(name, host_id)
        rescue error : Error
          Audit.record("drift.adopt", actor, name, {"error" => error.message.to_s}, Audit::Result::Failed)
          raise error
        end
        Audit.record("drift.adopt", actor, name, {"host_id" => host_id.to_s})
        Repo.find!(vm_id)
      end

      private def self.adopt_checked(name : String, host_id : Int64) : Int64
        unless name.matches?(Service::NAME_PATTERN)
          raise ValidationError.new("#{name} isn't a name Hot Dish can manage. Rename the domain in libvirt first. Names use lowercase letters, numbers and hyphens, and start with a letter")
        end
        raise ValidationError.new("Hot Dish already manages a VM named #{name}") if Repo.find_by_name?(name)
        host = Hosts.get?(host_id) || raise ValidationError.new("host #{host_id} isn't connected")
        info = begin
          host.adopt_info(name)
        rescue error : Host::Error
          raise Error.new("couldn't read #{name} from #{host.name}: #{error.message}")
        end
        image = Images.default_for(Images.arch_for(host)) || Images.all.first? || raise Error.new("add an image before adopting a VM")
        desired = info.state.up? ? "running" : "stopped"
        insert_adopted(host_id, name, info, image, desired)
      rescue error : SQLite3::Exception
        raise ValidationError.new("Hot Dish already manages a VM with the name #{name} or the same MAC address") if VMs.unique_violation?(error)
        raise error
      end

      private def self.insert_adopted(host_id : Int64, name : String, info : HostTypes::DomainInfo, image : Image, desired : String) : Int64
        Hotdish.db.transaction do |conn|
          mac = info.macs.first?.try(&.downcase)
          if mac && conn.query_one?("SELECT 1 FROM vms WHERE mac = ?", mac, as: Int32)
            raise ValidationError.new("the MAC address of #{name} (#{mac}) already belongs to another VM")
          end
          mac ||= Service.unique_mac(conn)
          row = Repository::NewVM.new(
            host_id: host_id, name: name, mac: mac, image_id: image.id,
            vcpus: info.vcpus, ram_mb: info.max_memory_kb // 1024, disk_gb: 0_i64,
            baseline: false, protected: true, username: Images.username_for(image),
            uuid: info.uuid, desired_state: desired, status: "ready", origin: "adopted"
          )
          id = Repository.new(conn).insert(row)
          conn.exec(Backups::Schedule::INSERT_SQL, id)
          id
        end
      end

      @@reports = {} of Int64 => {Report, Int64}
      @@reports_mutex = Mutex.new

      def self.last_report(host_id : Int64) : {Report, Int64}?
        @@reports_mutex.synchronize { @@reports[host_id]? }
      end

      def self.store_report(host_id : Int64, report : Report) : Nil
        stamp = Time.utc.to_unix
        @@reports_mutex.synchronize { @@reports[host_id] = {report, stamp} }
      end

      def self.clear_reports : Nil
        @@reports_mutex.synchronize { @@reports.clear }
      end

      def self.refresh(host_id : Int64, actor : Audit::Actor) : Int64
        host = Hosts.get?(host_id) || raise ValidationError.new("host #{host_id} isn't connected")
        Jobs.enqueue("drift.refresh", host_id: host.id, actor: actor, subject: Jobs::Subject.host(host.id, host.name)) do |reporter|
          reporter.phase("checking #{host.name} against libvirt")
          fresh = report(host.id)
          store_report(host.id, fresh)
          reporter.log(fresh.empty? ? "nothing has drifted" : fresh.summary)
        end
      end

      CHECK_EVERY = 5.minutes

      def self.start : Nil
        Runtime.every(30.seconds, "drift") do
          Hosts.all.each { |host| check(host) if due?(host.id) }
        end
      end

      def self.due?(host_id : Int64, now : Int64 = Time.utc.to_unix) : Bool
        stamp = last_report(host_id).try(&.[1])
        stamp.nil? || now - stamp >= CHECK_EVERY.total_seconds.to_i
      end

      def self.check(host : Host) : Report?
        report = self.report(host.id)
        store_report(host.id, report)
        subject = "drift:#{host.name}"
        if report.empty?
          Monitoring::Alerts.resolve("host_drift", subject)
        else
          Monitoring::Alerts.fire("host_drift", subject, "#{host.name} no longer matches what Hot Dish has on record: #{report.summary}", host.id)
        end
        report
      rescue error : Host::Error
        Log.warn { "skipped the drift check for #{host.name}: #{error.message}" }
        nil
      end

      private def self.orphan_ips(host_id : Int64) : Array(OrphanIp)
        Hotdish.db.reader.query_all(<<-SQL, host_id) { |rs| OrphanIp.new(rs.read(String), rs.read(String), rs.read(String)) }
          SELECT i.address, i.state, s.cidr
          FROM ips i JOIN subnets s ON s.id = i.subnet_id
          WHERE s.host_id = ? AND i.state IN ('used', 'reserved')
            AND (i.vm_id IS NULL OR NOT EXISTS (SELECT 1 FROM vms v WHERE v.id = i.vm_id))
          ORDER BY s.id, i.position
          SQL
      end

      private def self.ip_mismatches(host : Host, known : Array(VM), domains : Array(HostTypes::DomainInfo)) : Array(IpMismatch)
        running = domains.select(&.state.up?).map(&.name).to_set
        known.flat_map do |vm|
          none = [] of IpMismatch
          next none unless vm.ready? && running.includes?(vm.name)
          expected = Repo.addresses(vm.id).select { |entry| entry.state == "used" }.map(&.address)
          next none if expected.empty?
          interfaces = begin
            host.guest_interfaces(vm.name)
          rescue Host::Error
            next none
          end
          next none if interfaces.empty?
          actual = interfaces.reject { |interface| interface.name == "lo" || interface.name == "tailscale0" }
            .flat_map(&.addresses).compact_map { |entry| IPv6.normalize_any(IPv4.strip_prefix(entry)) }.reject { |entry| IPv6.link_local?(entry) }
          (expected - actual).map { |missing| IpMismatch.new(vm.name, missing, actual) }
        end
      end
    end
  end
end
