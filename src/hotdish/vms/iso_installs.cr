require "./service"
require "./guest_os"
require "./iso_agent"
require "./limits"
require "./networking"
require "../isos"

module Hotdish
  module VMs
    module IsoInstalls
      record System, id : String, label : String, osinfo : String, windows : Bool, tpm : Bool, firmware : String

      SYSTEMS = [
        System.new("linux", "Linux", "linux2022", false, false, "uefi"),
        System.new("windows-11", "Windows 11", "win11", true, true, "uefi"),
        System.new("windows-10", "Windows 10", "win10", true, false, "uefi"),
        System.new("windows-server-2025", "Windows Server 2025", "win2k25", true, true, "uefi"),
        System.new("windows-server-2022", "Windows Server 2022", "win2k22", true, false, "uefi"),
        System.new("windows-server-2019", "Windows Server 2019", "win2k19", true, false, "uefi"),
        System.new("freebsd", "FreeBSD", "freebsd14.0", false, false, "uefi"),
        System.new("other", "Something else", "generic", false, false, "bios"),
      ]

      record Params,
        name : String,
        iso_id : Int64,
        vcpus : Int32,
        ram_mb : Int64,
        disk_gb : Int64,
        system : String = "linux",
        drivers_iso_id : Int64? = nil,
        address : String? = nil,
        firmware : String? = nil,
        tpm : Bool? = nil,
        protected : Bool = true,
        firewall_ids : Array(Int64) = [] of Int64

      record Install,
        vm_id : Int64,
        iso_id : Int64?,
        iso_name : String,
        drivers_iso_id : Int64?,
        drivers_iso_name : String?,
        firmware : String,
        windows : Bool,
        tpm : Bool,
        osinfo : String,
        agent_seen_at : Int64?,
        ejected_at : Int64?,
        created_at : Int64 do
        include JSON::Serializable

        def agent_seen? : Bool
          !agent_seen_at.nil?
        end

        def ejected? : Bool
          !ejected_at.nil?
        end
      end

      COLUMNS = "vm_id, iso_id, iso_name, drivers_iso_id, drivers_iso_name, firmware, windows, tpm, osinfo, agent_seen_at, ejected_at, created_at"

      def self.netmask(prefix : Int32) : String
        bits = prefix <= 0 ? 0_u32 : (0xFFFFFFFF_u32 << (32 - prefix.clamp(1, 32)))
        [24, 16, 8, 0].map { |shift| ((bits >> shift) & 0xFF).to_s }.join('.')
      end

      def self.system?(id : String) : System?
        SYSTEMS.find { |system| system.id == id }
      end

      def self.find?(vm_id : Int64) : Install?
        Hotdish.db.reader.query_one?("SELECT #{COLUMNS} FROM vm_iso_installs WHERE vm_id = ?", vm_id) do |rs|
          Install.new(rs.read(Int64), rs.read(Int64?), rs.read(String), rs.read(Int64?), rs.read(String?), rs.read(String),
            rs.read(Int64) == 1, rs.read(Int64) == 1, rs.read(String), rs.read(Int64?), rs.read(Int64?), rs.read(Int64))
        end
      end

      def self.waiting_for_agent?(vm_id : Int64) : Bool
        find?(vm_id).try { |install| !install.agent_seen? } || false
      end

      def self.pending_agent_names(host_id : Int64) : Set(String)
        IsoAgent.pending_names(host_id)
      end

      def self.agent_answered(host_id : Int64, name : String) : Bool
        IsoAgent.answered(host_id, name)
      end

      def self.create(params : Params, actor : Audit::Actor) : {VM, Int64}
        create_checked(params, actor)
      rescue error : Error
        Audit.record("vm.create", actor, params.name, {"source" => "iso", "error" => error.message.to_s}, Audit::Result::Failed)
        raise error
      rescue error : Host::Error
        Audit.record("vm.create", actor, params.name, {"source" => "iso", "error" => error.message.to_s}, Audit::Result::Failed)
        raise Error.new("couldn't reach the host: #{error.message}")
      end

      def self.eject(vm : VM, actor : Audit::Actor) : Array(String)
        install = find?(vm.id) || raise ValidationError.new("#{vm.name} wasn't installed from an ISO, so there's nothing to eject")
        Service.guarded(vm, actor, "vm.eject_iso", {"iso" => install.iso_name}) do |current|
          host = Service.host_for(current)
          ejected = host.eject_iso(current.name)
          Hotdish.db.writer.exec("UPDATE vm_iso_installs SET ejected_at = unixepoch() WHERE vm_id = ?", current.id)
          Repo.publish_state(current.id)
          ejected
        end
      end

      private def self.create_checked(params : Params, actor : Audit::Actor) : {VM, Int64}
        name = params.name.strip
        raise ValidationError.new(Names::RULES) unless Names.valid?(name)
        raise ValidationError.new("a VM named #{name} already exists") if Repo.find_by_name?(name)
        raise ValidationError.new("pick between 1 and #{Service::MAX_VCPUS} vCPUs") unless params.vcpus >= 1 && params.vcpus <= Service::MAX_VCPUS
        raise ValidationError.new("give the VM at least #{Service::MIN_RAM_MB} MB of RAM") if params.ram_mb < Service::MIN_RAM_MB
        raise ValidationError.new("give the VM at least #{Service::MIN_DISK_GB} GB of disk") if params.disk_gb < Service::MIN_DISK_GB
        system = system?(params.system) || raise ValidationError.new("pick what you're installing: #{SYSTEMS.map(&.id).join(", ")}")
        firmware = params.firmware.try(&.strip.presence) || system.firmware
        raise ValidationError.new("firmware has to be uefi or bios") unless {"uefi", "bios"}.includes?(firmware)
        tpm = params.tpm.nil? ? system.tpm : params.tpm.not_nil!
        raise ValidationError.new("#{system.label} needs UEFI firmware for its TPM. Pick UEFI, or turn the TPM off") if tpm && firmware == "bios"
        iso = Isos::Repo.find?(params.iso_id) || raise ValidationError.new("ISO #{params.iso_id} doesn't exist")
        raise ValidationError.new("#{iso.name} isn't ready yet") unless iso.ready?
        drivers = params.drivers_iso_id.try do |id|
          found = Isos::Repo.find?(id) || raise ValidationError.new("ISO #{id} doesn't exist")
          raise ValidationError.new("#{found.name} isn't ready yet") unless found.ready?
          raise ValidationError.new("the drivers ISO has to be on the same host as #{iso.name}") unless found.host_id == iso.host_id
          raise ValidationError.new("the drivers ISO can't be the same ISO you're installing from") if found.id == iso.id
          found
        end
        firewalls = Firewalls::Service.resolve(params.firewall_ids)
        host = Hosts.get?(iso.host_id) || raise ValidationError.new("the host that has #{iso.name} isn't connected")
        raise ValidationError.new(host.iso_refusal) unless host.supports?("isos")
        if VirtInstallArch.arm?(host.arch) && firmware == "bios"
          firmware = "uefi"
        end
        limits = Limits.defaults
        Limits.check_host!(host, limits)
        v6_note = ipv6_note(host)

        vm_id, address, mac = Service.create_lock.synchronize do
          Intake.check!(host.id, host.name)
          reasons = Capacity.check(host, params.vcpus, params.ram_mb, params.disk_gb)
          raise CapacityError.new(reasons) unless reasons.empty?
          raise ValidationError.new("#{host.name} already has a VM named #{name} that Hot Dish doesn't manage. Adopt it from Settings, Drift instead") if host.domain(name)
          image = Images.find_by_name?(host.arch == "arm64" ? "iso-arm64" : "iso") || raise Error.new("the ISO image record is missing from the database. Run the migrations")
          insert(name, params, host, image, iso, drivers, system, firewalls, limits, v6_note.nil?, firmware, tpm)
        end
        ipv6 = IpPool.ipv6_for(vm_id)

        begin
          spec = HostTypes::IsoInstallSpec.new(
            name: name,
            vcpus: params.vcpus,
            ram_mb: params.ram_mb,
            disk_gb: params.disk_gb,
            folder: Isos.folder_for(host.id),
            iso: iso.name,
            drivers_iso: drivers.try(&.name),
            network: Networking.network_spec(Service.bridge_for(host), mac, address, ipv6),
            firmware: firmware,
            osinfo: system.osinfo,
            windows: system.windows,
            tpm: tpm,
            virt_type: Settings.string("host.virt_type"),
            firewall_rules: Firewalls::Repo.rules_for(firewalls.map(&.id)).try { |rules| rules.map(&.to_host).uniq },
            cpu_mode: HostDefaults.cpu_mode(host.id),
            return_memory: HostDefaults.return_memory?(host.id)
          )
          job_params = {"source" => "iso", "iso" => iso.name, "address" => address.address, "vcpus" => params.vcpus.to_s, "ram_mb" => params.ram_mb.to_s, "disk_gb" => params.disk_gb.to_s, "firmware" => firmware, "system" => system.id}
          ipv6.try { |entry| job_params["ipv6"] = entry.address }
          job_id = Service.enqueue_claimed("vm.create", host, vm_id, name, actor, job_params) do |reporter|
            v6_note.try { |note| reporter.log(note) if IpPool.ipv6_block?(host.id) }
            Service.complete_create(vm_id, name, address.id, address.address, actor, reporter) do
              network = Vlans.network_for(host, spec.network, address.vlan, reporter)
              Networking.prepare_ipv6(host, network, reporter)
              uuid = host.provision_iso(spec.copy_with(network: network), reporter)
              unless limits.none?
                reporter.phase("setting speed limits")
                host.set_vm_limits(name, mac, limits)
              end
              uuid
            end
          end
        rescue error
          abort(vm_id)
          raise error
        end

        Audit.record("vm.create", actor, name, {
          "source"    => "iso",
          "host"      => host.name,
          "iso"       => iso.name,
          "drivers"   => drivers.try(&.name) || "",
          "system"    => system.id,
          "firmware"  => firmware,
          "tpm"       => tpm.to_s,
          "address"   => address.address,
          "ipv6"      => ipv6.try(&.address) || "",
          "vcpus"     => params.vcpus.to_s,
          "ram_mb"    => params.ram_mb.to_s,
          "disk_gb"   => params.disk_gb.to_s,
          "protected" => params.protected.to_s,
          "firewalls" => firewalls.map(&.name).join(", "),
          "job_id"    => job_id.to_s,
        })
        {Repo.find!(vm_id), job_id}
      end

      def self.ipv6_note(host : Host) : String?
        return nil if host.ipv6? && host.supports?("iso_ipv6")
        "#{host.name} has an IPv6 block, but its agent is too old to give ISO-installed VMs an IPv6 address, so this VM only gets IPv4. Update the agent on #{host.name} to fix that"
      end

      private def self.insert(name : String, params : Params, host : Host, image : Image, iso : Isos::Iso, drivers : Isos::Iso?, system : System, firewalls : Array(Firewalls::Firewall), limits : HostTypes::VmLimits, ipv6 : Bool, firmware : String, tpm : Bool) : {Int64, IpPool::Address, String}
        Hotdish.db.transaction do |conn|
          raise ValidationError.new("a VM named #{name} already exists") if conn.query_one?("SELECT 1 FROM vms WHERE name = ?", name, as: Int32)
          row_id, provider_mac = IpPool.pick(conn, host.id, params.address)
          new_mac = provider_mac || Service.unique_mac(conn)
          id = conn.exec(<<-SQL, host.id, name, new_mac, image.id, params.protected ? 1 : 0, params.vcpus, params.ram_mb, params.disk_gb).last_insert_id
            INSERT INTO vms (host_id, name, mac, image_id, script_id, baseline, protected, vcpus, ram_mb, disk_gb, desired_state, status, username)
            VALUES (?, ?, ?, ?, NULL, 0, ?, ?, ?, ?, 'running', 'provisioning', '')
            SQL
          CreatedWith.record(conn, id)
          Limits.store(conn, id, limits)
          conn.exec(<<-SQL, id, iso.id, iso.name, drivers.try(&.id), drivers.try(&.name), firmware, system.windows ? 1 : 0, tpm ? 1 : 0, system.osinfo)
            INSERT INTO vm_iso_installs (vm_id, iso_id, iso_name, drivers_iso_id, drivers_iso_name, firmware, windows, tpm, osinfo)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            SQL
          Firewalls::Repo.assign(conn, id, firewalls.map(&.id))
          reserved = IpPool.assign(conn, row_id, id, true)
          if ipv6 && IpPool.ipv6_block_in?(conn, host.id, IpPool::VlanMatch.only(reserved.vlan))
            IpPool.reserve_ipv6_in(conn, host.id, id, nil, IpPool::VlanMatch.only(reserved.vlan))
          end
          conn.exec("INSERT INTO backup_schedules (vm_id) VALUES (?)", id)
          {id, reserved, new_mac}
        end
      rescue error : SQLite3::Exception
        raise ValidationError.new("a VM named #{name} already exists") if VMs.unique_violation?(error) && error.message.to_s.includes?("vms.name")
        raise error
      end

      private def self.abort(vm_id : Int64) : Nil
        Hotdish.db.transaction do |conn|
          IpPool.release_in(conn, vm_id)
          conn.exec("DELETE FROM vm_iso_installs WHERE vm_id = ?", vm_id)
          conn.exec("DELETE FROM vms WHERE id = ?", vm_id)
        end
      end

      module VirtInstallArch
        def self.arm?(arch : String) : Bool
          {"arm64", "aarch64"}.includes?(arch.downcase)
        end
      end
    end
  end
end
