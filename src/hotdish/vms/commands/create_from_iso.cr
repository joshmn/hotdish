module Hotdish
  module VMs
    module Commands
      class CreateFromIso
        def initialize(@params : IsoInstalls::Params, @actor : Audit::Actor)
        end

        def call : {VM, Int64}
          create_checked(@params, @actor)
        rescue error : Error
          Audit.record("vm.create", @actor, @params.name, {"source" => "iso", "error" => error.message.to_s}, Audit::Result::Failed)
          raise error
        rescue error : Host::Error
          Audit.record("vm.create", @actor, @params.name, {"source" => "iso", "error" => error.message.to_s}, Audit::Result::Failed)
          raise Error.new("couldn't reach the host: #{error.message}")
        end

        private def create_checked(params : IsoInstalls::Params, actor : Audit::Actor) : {VM, Int64}
          name = params.name.strip
          raise ValidationError.new(Names::RULES) unless Names.valid?(name)
          raise ValidationError.new("a VM named #{name} already exists") if Repo.find_by_name?(name)
          raise ValidationError.new("pick between 1 and #{Service::MAX_VCPUS} vCPUs") unless params.vcpus >= 1 && params.vcpus <= Service::MAX_VCPUS
          raise ValidationError.new("give the VM at least #{Service::MIN_RAM_MB} MB of RAM") if params.ram_mb < Service::MIN_RAM_MB
          raise ValidationError.new("give the VM at least #{Service::MIN_DISK_GB} GB of disk") if params.disk_gb < Service::MIN_DISK_GB
          system = IsoSystem.new.system?(params.system) || raise ValidationError.new("pick what you're installing: #{IsoInstalls::SYSTEMS.map(&.id).join(", ")}")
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
          if IsoInstalls::VirtInstallArch.arm?(host.arch) && firmware == "bios"
            firmware = "uefi"
          end
          limits = Limits.defaults
          Limits.check_host!(host, limits)
          v6_note = IsoSystem.new.ipv6_note(host)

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

        private def insert(name : String, params : IsoInstalls::Params, host : Host, image : Image, iso : Isos::Iso, drivers : Isos::Iso?, system : IsoInstalls::System, firewalls : Array(Firewalls::Firewall), limits : HostTypes::VmLimits, ipv6 : Bool, firmware : String, tpm : Bool) : {Int64, IpPool::Address, String}
          Hotdish.db.transaction do |conn|
            raise ValidationError.new("a VM named #{name} already exists") if conn.query_one?("SELECT 1 FROM vms WHERE name = ?", name, as: Int32)
            row_id, provider_mac = IpPool.pick(conn, host.id, params.address)
            new_mac = provider_mac || Service.unique_mac(conn)
            row = Repository::NewVM.new(
              host_id: host.id, name: name, mac: new_mac, image_id: image.id,
              vcpus: params.vcpus, ram_mb: params.ram_mb, disk_gb: params.disk_gb,
              baseline: false, protected: params.protected
            )
            id = Repository.new(conn).insert(row)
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
            conn.exec(Backups::Schedule::INSERT_SQL, id)
            {id, reserved, new_mac}
          end
        rescue error : SQLite3::Exception
          raise ValidationError.new("a VM named #{name} already exists") if VMs.unique_violation?(error) && error.message.to_s.includes?("vms.name")
          raise error
        end

        private def abort(vm_id : Int64) : Nil
          Hotdish.db.transaction do |conn|
            IpPool.release_in(conn, vm_id)
            conn.exec("DELETE FROM vm_iso_installs WHERE vm_id = ?", vm_id)
            conn.exec("DELETE FROM vms WHERE id = ?", vm_id)
          end
        end
      end
    end
  end
end
