require "./errors"
require "./names"
require "./name_ideas"
require "./vm"
require "./ip_pool"
require "./capacity"
require "./images"
require "./systems"
require "./scripts"
require "./created_with"
require "./passwords"
require "./intake"
require "./host_defaults"
require "./locks"
require "./vlans"
require "./limits"
require "./networking"
require "./pending"
require "./cached_images"
require "../private_networks"
require "../ssh_keys"
require "../keys"
require "../firewalls"

module Hotdish
  module VMs
    module Service
      NAME_PATTERN = Names::PATTERN
      MIN_RAM_MB   = 256_i64
      MIN_DISK_GB  =   5_i64
      MAX_VCPUS    =     256
      MAX_NOTES    =  20_000

      record CreateParams,
        name : String,
        host_id : Int64?,
        image_id : Int64?,
        vcpus : Int32,
        ram_mb : Int64,
        disk_gb : Int64,
        address : String? = nil,
        ssh_key_ids : Array(Int64)? = nil,
        script_ids : Array(Int64) = [] of Int64,
        baseline : Bool = true,
        protected : Bool = true,
        private_network_ids : Array(Int64) = [] of Int64,
        firewall_ids : Array(Int64) = [] of Int64,
        password : String? = nil,
        password_hash : String? = nil,
        ssh_password : Bool = false,
        ip_version : String = "both",
        address6 : String? = nil,
        os : String? = nil,
        extra_ipv4 : Int32 = 0,
        extra_ipv6 : Int32 = 0,
        extra_addresses : Array(String) = [] of String do
        def extras4 : Array(String)
          extra_addresses.compact_map { |text| IPv4.parse?(text).try { |value| IPv4.format(value) } }.uniq
        end

        def extras6 : Array(String)
          extra_addresses.compact_map { |text| IPv6.parse?(text).try { |value| IPv6.format(value) } }.uniq
        end

        def count4 : Int32
          {extra_ipv4, extras4.size}.max
        end

        def count6 : Int32
          {extra_ipv6, extras6.size}.max
        end
      end

      IP_VERSIONS = {"both", "ipv4", "ipv6"}

      record HostCandidate, host : Host, free_ram_mb : Int64, reasons : Array(String), capacity : HostTypes::Capacity do
        def fits? : Bool
          reasons.empty?
        end
      end

      alias CapacitySource = Proc(Host, HostTypes::Capacity?)

      record HostPlacement, host : Host, state : String, candidate : HostCandidate?, sampled_at : Int64? do
        def fits? : Bool
          candidate.try(&.fits?) || false
        end
      end

      LIVE_CAPACITY = ->(host : Host) { host.capacity.as(HostTypes::Capacity?) }

      @@create_lock = Mutex.new

      def self.create_lock : Mutex
        @@create_lock
      end

      class_property poll_interval : Time::Span = 2.seconds
      class_property shutdown_timeout : Time::Span = 120.seconds
      class_property force_off_timeout : Time::Span = 15.seconds
      class_property address_timeout : Time::Span = 60.seconds
      class_property netplan_timeout : Time::Span = 15.seconds

      def self.create(params : CreateParams, actor : Audit::Actor) : {VM, Int64}
        create_checked(params, actor)
      rescue error : Error
        Audit.record("vm.create", actor, params.name, {"error" => error.message.to_s}, Audit::Result::Failed)
        raise error
      rescue error : Host::Error
        Audit.record("vm.create", actor, params.name, {"error" => error.message.to_s}, Audit::Result::Failed)
        raise Error.new("couldn't reach the host: #{error.message}")
      end

      def self.start(vm : VM, actor : Audit::Actor) : Nil
        power(vm, actor, "vm.start", HostTypes::PowerAction::Start, "running", false)
      end

      def self.stop(vm : VM, actor : Audit::Actor) : Nil
        power(vm, actor, "vm.stop", HostTypes::PowerAction::Shutdown, "stopped", true)
      end

      def self.force_off(vm : VM, actor : Audit::Actor) : Nil
        power(vm, actor, "vm.force_off", HostTypes::PowerAction::ForceOff, "stopped", true)
      end

      def self.reboot(vm : VM, actor : Audit::Actor) : Nil
        power(vm, actor, "vm.reboot", HostTypes::PowerAction::Reboot, nil, false)
      end

      def self.set_protected(vm : VM, on : Bool, typed_name : String?, actor : Audit::Actor) : Nil
        guarded(vm, actor, on ? "vm.protect" : "vm.unprotect", ready: false) do |current|
          if !on && typed_name != current.name
            raise ValidationError.new("type #{current.name} to turn protection off")
          end
          Hotdish.db.writer.exec("UPDATE vms SET protected = ?, updated_at = unixepoch() WHERE id = ?", on ? 1 : 0, current.id)
          Repo.publish_state(current.id)
        end
      end

      def self.delete(vm : VM, typed_name : String, actor : Audit::Actor) : Int64
        guarded(vm, actor, "vm.delete", ready: false) do |current|
          raise ValidationError.new("type #{current.name} to confirm the delete") unless typed_name == current.name
          raise ProtectedError.new("#{current.name} is protected, so it can't be deleted. Turn protection off first") if current.protected?
          raise Error.new("#{current.name} is still being created. Let it finish or fail, then clean it up") if current.provisioning?
          raise Error.new("#{current.name} is already being deleted") if current.deleting?
          raise Error.new("#{current.name} is in rescue mode. Leave rescue mode first, then delete it") if current.rescue?
          begin_removal(current, actor, "vm.delete", "vm.deleted")
        end
      end

      def self.cleanup(vm : VM, typed_name : String, actor : Audit::Actor) : Int64
        guarded(vm, actor, "vm.cleanup", ready: false) do |current|
          raise ValidationError.new("type #{current.name} to confirm the cleanup") unless typed_name == current.name
          raise Error.new("#{current.name} didn't fail, so there's nothing to clean up") unless current.failed?
          begin_removal(current, actor, "vm.cleanup", "vm.cleaned")
        end
      end

      def self.update_notes(vm : VM, notes : String, actor : Audit::Actor) : Nil
        raise ValidationError.new("notes can't be longer than #{MAX_NOTES} characters") if notes.size > MAX_NOTES
        guarded(vm, actor, "vm.notes", {"length" => notes.size.to_s}, ready: false) do |current|
          Hotdish.db.writer.exec("UPDATE vms SET notes = ?, updated_at = unixepoch() WHERE id = ?", notes, current.id)
        end
      end

      def self.unique_mac(conn : DB::Connection) : String
        20.times do
          bytes = Random::Secure.random_bytes(3)
          mac = "52:54:00:" + bytes.map { |byte| byte.to_s(16).rjust(2, '0') }.join(':')
          return mac unless conn.query_one?("SELECT 1 FROM vms WHERE mac = ?", mac, as: Int32)
        end
        raise Error.new("couldn't find an unused MAC address after 20 tries")
      end

      def self.host_for(vm : VM) : Host
        Hosts.get?(vm.host_id) || raise Error.new("#{vm.name}'s host isn't connected right now")
      end

      def self.guarded(vm : VM, actor : Audit::Actor, action : String, details : Hash(String, String) = {} of String => String, ready : Bool = true, & : VM -> T) : T forall T
        held = false
        begin
          ensure_ready!(Repo.find!(vm.id)) if ready
          unless Locks.try_hold(vm.host_id, vm.name)
            raise BusyError.new("#{vm.name} is busy with another job. Try again in a moment")
          end
          held = true
          Jobs.with_vm_lock(vm.host_id, vm.name) do
            current = Repo.find!(vm.id)
            ensure_ready!(current) if ready
            result = yield current
            Audit.record(action, actor, current.name, details)
            result
          end
        ensure
          Locks.release(vm.host_id, vm.name) if held
        end
      rescue error : Error
        Audit.record(action, actor, vm.name, details.merge({"error" => error.message.to_s}), Audit::Result::Failed)
        raise error
      rescue error : Host::Error
        message = "#{vm.name}: #{error.message}"
        Audit.record(action, actor, vm.name, details.merge({"error" => message}), Audit::Result::Failed)
        raise Error.new(message)
      end

      def self.ensure_ready!(vm : VM) : Nil
        case vm.status
        when "ready"
          return
        when "provisioning"
          raise Error.new("#{vm.name} is still being created")
        when "deleting"
          raise Error.new("#{vm.name} is being deleted")
        when "rescue"
          raise Error.new("#{vm.name} is in rescue mode. Leave rescue mode first")
        else
          raise Error.new("#{vm.name} failed to create. Clean it up or delete it")
        end
      end

      private def self.power(vm : VM, actor : Audit::Actor, action : String, power_action : HostTypes::PowerAction, desired : String?, needs_unprotected : Bool) : Nil
        guarded(vm, actor, action) do |current|
          if needs_unprotected && current.protected?
            raise ProtectedError.new("#{current.name} is protected, so it can't be #{action == "vm.stop" ? "stopped" : "forced off"}. Turn protection off first")
          end
          previous = current.desired_state
          Repo.set_desired_state(current.id, desired) if desired
          begin
            host_for(current).power(current.name, power_action)
          rescue error
            Repo.set_desired_state(current.id, previous) if desired
            raise error
          end
          Hotdish.db.writer.exec("UPDATE vm_disks SET pending_start = 0 WHERE vm_id = ?", current.id) if power_action.start?
          Pending.refresh(current) if power_action.start? || power_action.force_off?
        end
      end

      private def self.create_checked(params : CreateParams, actor : Audit::Actor) : {VM, Int64}
        name = params.name.strip
        raise ValidationError.new(Names::RULES) unless Names.valid?(name)
        raise ValidationError.new("there's already a VM named #{name}") if Repo.find_by_name?(name)
        validate_sizes(params)
        scripts = startup_scripts(params)
        keys = resolve_keys(params.ssh_key_ids)
        networks = private_networks_for(params)
        if params.host_id.nil? && (first = networks.first?)
          params = params.copy_with(host_id: first.host_id)
        end
        firewalls = Firewalls::Service.resolve(params.firewall_ids)
        password_hash = create_password_hash(params)
        check_ip_version!(params)

        host, image, vm_id, address, mac, skipped_v6 = @@create_lock.synchronize do
          chosen = select_host(params)
          raise ValidationError.new("#{chosen.name} already has a VM named #{name} that Hot Dish doesn't manage. Adopt it from Settings, Drift instead") if chosen.domain(name)
          chosen_image = resolve_image(params.image_id, chosen, params.os)
          v6_note = ipv6_gate(chosen, params)
          wanted = v6_note ? params.copy_with(ip_version: "ipv4", address6: nil) : params
          new_id, reserved, new_mac = insert_vm(name, wanted, chosen, chosen_image, scripts, firewalls, keys)
          {chosen, chosen_image, new_id, reserved, new_mac, v6_note}
        end

        begin
          raise ValidationError.new(host.passwords_too_old) if password_hash && !host.sets_vm_passwords?
          network = Networking.network_spec_for(vm_id, mac, bridge_for(host)) || raise Error.new("the addresses reserved for #{name} went missing")
          spec = build_spec(name, params, host, image, network, keys, scripts, firewalls)
          spec = spec.copy_with(password_hash: password_hash, ssh_password: params.ssh_password) if password_hash
          Passwords.record(vm_id, "set", params.ssh_password) if password_hash
          job_id = enqueue_create(host, vm_id, spec, address, networks, actor, skipped_v6)
        rescue error
          abort_create(vm_id)
          raise error
        end

        Audit.record("vm.create", actor, name, {
          "host"      => host.name,
          "image"     => image.name,
          "address"   => address.address,
          "ipv6"      => IpPool.ipv6_for(vm_id).try(&.address) || "",
          "extra"     => (Networking.split(IpPool.addresses_for(vm_id)).try(&.[2]) || [] of IpPool::Address).map(&.address).join(", "),
          "vcpus"     => params.vcpus.to_s,
          "ram_mb"    => params.ram_mb.to_s,
          "disk_gb"   => params.disk_gb.to_s,
          "protected" => params.protected.to_s,
          "baseline"  => params.baseline.to_s,
          "scripts"   => scripts.map(&.name).join(", "),
          "firewalls" => firewalls.map(&.name).join(", "),
          "job_id"    => job_id.to_s,
        }.merge(create_extras(address, networks)).merge(password_details(password_hash, params.ssh_password)))
        {Repo.find!(vm_id), job_id}
      end

      private def self.create_password_hash(params : CreateParams) : String?
        hash = Passwords.hash_from(params.password, params.password_hash)
        if params.ssh_password && hash.nil?
          raise ValidationError.new("SSH password login is on but no password is set. Set one, or turn SSH password login off")
        end
        hash
      end

      private def self.password_details(password_hash : String?, ssh_password : Bool) : Hash(String, String)
        return {} of String => String unless password_hash
        details = {"password" => "set"}
        details["ssh_password"] = "on" if ssh_password
        details
      end

      private def self.private_networks_for(params : CreateParams) : Array(PrivateNetworks::Network)
        networks = params.private_network_ids.uniq.map do |id|
          PrivateNetworks::Repo.find?(id) || raise ValidationError.new("private network #{id} doesn't exist")
        end
        return networks if networks.empty?
        if wanted = params.host_id
          if stray = networks.find { |network| network.host_id != wanted }
            raise ValidationError.new("private network #{stray.name} is on a different host. A VM can only join private networks on its own host")
          end
        elsif networks.map(&.host_id).uniq.size > 1
          raise ValidationError.new("those private networks live on different hosts. A VM can only join private networks on its own host")
        end
        networks
      end

      private def self.create_extras(address : IpPool::Address, networks : Array(PrivateNetworks::Network)) : Hash(String, String)
        extras = {} of String => String
        address.vlan.try { |vlan| extras["vlan"] = vlan.to_s }
        extras["private_networks"] = networks.map(&.name).join(", ") unless networks.empty?
        extras
      end

      private def self.join_private_networks(vm_id : Int64, networks : Array(PrivateNetworks::Network), actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
        return if networks.empty?
        vm = Repo.find?(vm_id)
        return unless vm
        networks.each do |network|
          begin
            job_id = PrivateNetworks::Service.join(network, vm, actor)
            reporter.log("started job #{job_id} to add #{vm.name} to the private network #{network.name}")
          rescue error : Error | Host::Error
            reporter.log("couldn't add #{vm.name} to the private network #{network.name}. #{error.message}")
          end
        end
      end

      private def self.startup_scripts(params : CreateParams) : Array(Script)
        scripts = Scripts.ordered(params.script_ids)
        params.baseline ? scripts.reject(&.builtin?) : scripts
      end

      private def self.insert_vm(name : String, params : CreateParams, host : Host, image : Image, scripts : Array(Script), firewalls : Array(Firewalls::Firewall), keys : Array(SSHKeys::Key) = [] of SSHKeys::Key) : {Int64, IpPool::Address, String}
        Hotdish.db.transaction do |conn|
          raise ValidationError.new("there's already a VM named #{name}") if conn.query_one?("SELECT 1 FROM vms WHERE name = ?", name, as: Int32)
          v6_only = params.ip_version == "ipv6"
          row_id, provider_mac = v6_only ? {nil, nil} : IpPool.pick(conn, host.id, params.address, exclude: params.extras4)
          new_mac = provider_mac || unique_mac(conn)
          id = conn.exec(<<-SQL, host.id, name, new_mac, image.id, scripts.first?.try(&.id), params.baseline ? 1 : 0, params.protected ? 1 : 0, params.vcpus, params.ram_mb, params.disk_gb, Images.username_for(image)).last_insert_id
            INSERT INTO vms (host_id, name, mac, image_id, script_id, baseline, protected, vcpus, ram_mb, disk_gb, desired_state, status, username)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'running', 'provisioning', ?)
            SQL
          CreatedWith.record(conn, id)
          Limits.store(conn, id, Limits.defaults)
          Scripts.assign(conn, id, scripts)
          Firewalls::Repo.assign(conn, id, firewalls.map(&.id))
          SSHKeys.record_for_vm(conn, id, keys)
          reserved = if row_id
                       IpPool.assign(conn, row_id, id, true)
                     else
                       IpPool.reserve_ipv6_in(conn, host.id, id, params.address6, IpPool::VlanMatch.any, true)
                     end
          same_vlan = IpPool::VlanMatch.only(reserved.vlan)
          if !v6_only && params.ip_version == "both" && (params.address6.presence || params.count6 > 0 || IpPool.ipv6_block_in?(conn, host.id, same_vlan))
            IpPool.reserve_ipv6_in(conn, host.id, id, params.address6, same_vlan)
          end
          reserve_extras(conn, host, id, new_mac, params, same_vlan, v6_only)
          conn.exec("INSERT INTO backup_schedules (vm_id) VALUES (?)", id)
          {id, reserved, new_mac}
        end
      rescue error : SQLite3::Exception
        raise ValidationError.new("there's already a VM named #{name}") if VMs.unique_violation?(error) && error.message.to_s.includes?("vms.name")
        raise error
      end

      private def self.reserve_extras(conn : DB::Connection, host : Host, vm_id : Int64, mac : String, params : CreateParams, same_vlan : IpPool::VlanMatch, v6_only : Bool) : Nil
        specific6 = params.extras6
        unless v6_only
          params.extras4.each { |text| IpPool.reserve_in(conn, host.id, vm_id, text, false, mac, same_vlan) }
          (params.count4 - params.extras4.size).times { IpPool.reserve_in(conn, host.id, vm_id, nil, false, mac, same_vlan) }
        end
        specific6.each { |text| IpPool.reserve_ipv6_in(conn, host.id, vm_id, text, same_vlan) }
        (params.count6 - specific6.size).times { IpPool.reserve_ipv6_in(conn, host.id, vm_id, nil, same_vlan) }
      end

      private def self.validate_sizes(params : CreateParams) : Nil
        raise ValidationError.new("vCPUs must be between 1 and #{MAX_VCPUS}") unless params.vcpus >= 1 && params.vcpus <= MAX_VCPUS
        raise ValidationError.new("RAM must be at least #{MIN_RAM_MB} MB") if params.ram_mb < MIN_RAM_MB
        raise ValidationError.new("disk must be at least #{MIN_DISK_GB} GB") if params.disk_gb < MIN_DISK_GB
      end

      private def self.resolve_keys(ids : Array(Int64)?) : Array(SSHKeys::Key)
        all = SSHKeys.all
        return all unless ids
        ids.uniq.map { |id| all.find { |key| key.id == id } || raise ValidationError.new("SSH key #{id} doesn't exist") }
      end

      private def self.resolve_image(image_id : Int64?, host : Host, os : String? = nil, keep : Int64? = nil) : Image
        arch = Images.arch_for(host)
        image = if os_id = os.try(&.strip.presence)
                  choice = Systems.find?(os_id) || raise ValidationError.new("there's no operating system called #{os_id}. List them with GET /api/v1/os")
                  found = Images.for_os_any?(choice.id, arch) || raise ValidationError.new("#{choice.label} isn't available for #{arch} hosts like #{host.name}")
                  check_turned_on!(found, keep)
                  found
                elsif image_id
                  found = Images.find?(image_id) || raise ValidationError.new("there's no image with that id")
                  check_turned_on!(found, keep)
                  found
                else
                  Images.default_for(arch) || raise ValidationError.new("there's no enabled #{arch} image to create the VM from")
                end
        check_os_support!(host, image)
        image
      end

      def self.check_turned_on!(image : Image, keep : Int64? = nil) : Nil
        return if image.enabled? || image.id == keep
        raise ValidationError.new("#{Images.label_for(image)} is turned off. Turn it on under Images or pick a different system")
      end

      def self.check_os_support!(host : Host, image : Image) : Nil
        label = Images.label_for(image)
        if image.custom? && !host.supports?("images")
          raise ValidationError.new("update #{host.name} first, its agent is too old to download your own images like #{label}")
        end
        return if image.family == "ubuntu"
        return if host.supports?("os_profiles")
        raise ValidationError.new("update #{host.name} first, its agent is too old to make anything but Ubuntu VMs, so it can't use #{label}")
      end

      private def self.select_host(params : CreateParams) : Host
        if host_id = params.host_id
          host = Hosts.get?(host_id) || raise ValidationError.new("host #{host_id} isn't connected")
          Intake.check!(host.id, host.name)
          reasons = Capacity.check(host, params.vcpus, params.ram_mb, params.disk_gb)
          raise CapacityError.new(reasons) unless reasons.empty?
          return host
        end

        online = Hosts.all.sort_by(&.id).select { |host| online?(host) }
        raise ValidationError.new("no host is online to create the VM on") if online.empty?
        closed = Intake.closed_ids
        open = online.reject { |host| closed.includes?(host.id) }
        if open.empty?
          raise ValidationError.new(Intake.message(online.first.name)) if online.size == 1
          raise ValidationError.new("none of the online hosts are taking new VMs. Turn on Accept new VMs on a host's Settings tab")
        end
        addressable = open.select { |host| address_available?(host, params) }
        if addressable.empty?
          if requested = params.address.presence
            if owner = online.find { |host| closed.includes?(host.id) && address_available?(host, requested) }
              raise ValidationError.new(Intake.message(owner.name))
            end
            raise ValidationError.new("#{requested} isn't in any online host's IP pool")
          end
          if params.ip_version == "ipv6" || params.count6 > 0
            raise PoolEmptyError.new("none of the online hosts has an IPv6 block. Add the block your provider gave you on the Network page")
          end
          if params.count4 > 0
            raise PoolEmptyError.new("no online host has #{params.count4 + 1} free addresses in its IP pool for the main address and #{params.count4} extra. Add a subnet or free some up on the Network page")
          end
          raise PoolEmptyError.new("no online host has a free address in its IP pool. Add a subnet or free one up on the Network page")
        end

        candidates = rank_hosts(addressable, params)
        raise ValidationError.new("no host is online to create the VM on") if candidates.empty?
        best = candidates.first
        unless best.fits?
          reasons = candidates.flat_map do |candidate|
            candidates.size == 1 ? candidate.reasons : candidate.reasons.map { |reason| "#{candidate.host.name}: #{reason}" }
          end
          raise CapacityError.new(reasons)
        end
        best.host
      end

      def self.rank_hosts(hosts : Array(Host), params : CreateParams, capacity : CapacitySource = LIVE_CAPACITY) : Array(HostCandidate)
        candidates = hosts.compact_map { |host| candidate_for(host, params, capacity) }
        candidates.each_with_index.to_a.sort_by do |(candidate, index)|
          candidate.fits? ? {0, -candidate.free_ram_mb, index} : {1, 0_i64, index}
        end.map(&.first)
      end

      def self.placement(hosts : Array(Host), params : CreateParams, sampled : Proc(Int64, {HostTypes::Capacity, Int64}?), pin : Int64? = nil) : {Array(HostPlacement), Int64?}
        closed = Intake.closed_ids
        states = {} of Int64 => String
        samples = {} of Int64 => {HostTypes::Capacity, Int64}
        eligible = [] of Host
        hosts.sort_by(&.id).each do |host|
          states[host.id] = if !online?(host)
                              "offline"
                            elsif closed.includes?(host.id)
                              "closed"
                            elsif pin && host.id != pin
                              "pinned"
                            elsif !address_available?(host, params)
                              "no_address"
                            elsif sample = sampled.call(host.id)
                              samples[host.id] = sample
                              eligible << host
                              "ok"
                            else
                              "no_sample"
                            end
        end
        cached = ->(host : Host) { samples[host.id]?.try(&.[0]).as(HostTypes::Capacity?) }
        ranked = rank_hosts(eligible, params, cached)
        by_id = ranked.to_h { |candidate| {candidate.host.id, candidate} }
        placements = hosts.sort_by(&.id).map do |host|
          HostPlacement.new(host, states[host.id], by_id[host.id]?, samples[host.id]?.try(&.[1]))
        end
        {placements, ranked.first?.try { |candidate| candidate.fits? ? candidate.host.id : nil }}
      end

      private def self.online?(host : Host) : Bool
        host.online?
      rescue Host::Error
        false
      end

      private def self.check_ip_version!(params : CreateParams) : Nil
        unless IP_VERSIONS.includes?(params.ip_version)
          raise ValidationError.new("ip_version must be both, ipv4 or ipv6")
        end
        if params.ip_version == "ipv6" && params.address.presence
          raise ValidationError.new("IPv6-only VMs don't get an IPv4 address, so leave it empty")
        end
        if params.ip_version == "ipv4" && params.address6.presence
          raise ValidationError.new("IPv4-only VMs don't get an IPv6 address, so leave it empty")
        end
        if (wanted = params.address6.presence) && !IPv6.valid?(wanted)
          raise ValidationError.new("#{wanted.strip} isn't an IPv6 address")
        end
        check_extras!(params)
      end

      private def self.check_extras!(params : CreateParams) : Nil
        raise ValidationError.new("the number of extra IPv4 addresses can't be negative") if params.extra_ipv4 < 0
        raise ValidationError.new("the number of extra IPv6 addresses can't be negative") if params.extra_ipv6 < 0
        params.extra_addresses.each do |text|
          raise ValidationError.new("#{text.strip.inspect} isn't an IP address") unless IPv6.normalize_any(text)
        end
        if params.extra_addresses.compact_map { |text| IPv6.normalize_any(text) }.uniq.size != params.extra_addresses.size
          raise ValidationError.new("each extra address can only be listed once")
        end
        if params.ip_version == "ipv6" && params.count4 > 0
          raise ValidationError.new("IPv6-only VMs don't get IPv4 addresses at first. Pick both, or add IPv4 addresses once the VM is running")
        end
        if params.ip_version == "ipv4" && params.count6 > 0
          raise ValidationError.new("IPv4-only VMs don't get IPv6 addresses. Pick both to give it extra IPv6 addresses")
        end
        main4 = params.address.presence.try { |text| IPv6.normalize_any(text) }
        if main4 && params.extras4.includes?(main4)
          raise ValidationError.new("#{main4} is already the main address, so it can't be an extra one too")
        end
        main6 = params.address6.presence.try { |text| IPv6.normalize_any(text) }
        if main6 && params.extras6.includes?(main6)
          raise ValidationError.new("#{main6} is already the IPv6 address, so it can't be an extra one too")
        end
        total = (params.ip_version == "both" ? 2 : 1) + params.count4 + params.count6
        if total > Networking::MAX_ADDRESSES
          raise ValidationError.new("a VM can have at most #{Networking::MAX_ADDRESSES} addresses")
        end
      end

      private def self.ipv6_gate(host : Host, params : CreateParams) : String?
        return nil if params.ip_version == "ipv4"
        return nil unless IpPool.ipv6_block?(host.id)
        return nil if host.ipv6?
        raise ValidationError.new(host.ipv6_update_message) if params.ip_version == "ipv6" || params.address6.presence || params.count6 > 0
        "#{host.name} has an IPv6 block but its agent is too old for IPv6, so this VM gets IPv4 only. Update the agent to give VMs IPv6"
      end

      private def self.address_available?(host : Host, params : CreateParams) : Bool
        return false if params.count6 > 0 && !IpPool.ipv6_block?(host.id)
        if params.ip_version == "ipv6"
          return IpPool.ipv6_block?(host.id)
        end
        return false unless address_available?(host, params.address)
        return true if params.count4 == 0
        IpPool.free_count(host.id) >= params.count4 + 1
      end

      private def self.address_available?(host : Host, address : String?) : Bool
        if requested = address.presence
          found = IpPool.find_address?(host.id, requested)
          !found.nil? && found.free?
        else
          IpPool.free_count(host.id) > 0
        end
      end

      private def self.candidate_for(host : Host, params : CreateParams, source : CapacitySource) : HostCandidate?
        cap = source.call(host) || return
        free = Capacity.free_ram_mb(cap) - Capacity.pending(host.id).ram_mb
        HostCandidate.new(host, free, Capacity.evaluate(cap, params.vcpus, params.ram_mb, params.disk_gb, 0_i64, host.id), cap)
      rescue Host::Error
        nil
      end

      def self.bridge_for(host : Host) : String
        stored = Hotdish.db.reader.query_one?("SELECT bridge FROM hosts WHERE id = ?", host.id, as: String?)
        stored.try(&.presence) || Settings.string("host.bridge")
      end

      def self.network_spec(bridge : String, mac : String, main : IpPool::Address, ipv6 : IpPool::Address?) : HostTypes::NetworkSpec
        Networking.network_spec(bridge, mac, main, ipv6)
      end

      def self.prepare_ipv6(host : Host, network : HostTypes::NetworkSpec, reporter : Jobs::Reporter) : Nil
        Networking.prepare_ipv6(host, network, reporter)
      end

      private def self.build_spec(name : String, params : CreateParams, host : Host, image : Image, network : HostTypes::NetworkSpec, keys : Array(SSHKeys::Key), chosen : Array(Script), firewalls : Array(Firewalls::Firewall)) : HostTypes::ProvisionSpec
        scripts = [] of HostTypes::StartupScript
        if params.baseline
          baseline = Scripts.baseline
          scripts << HostTypes::StartupScript.new(baseline.name, baseline.body)
        end
        chosen.each { |script| scripts << HostTypes::StartupScript.new(script.name, script.body) }
        image_spec = Images.to_spec(image)
        limits = Limits.for_name(name)
        Limits.check_host!(host, limits)
        HostTypes::ProvisionSpec.new(
          name: name,
          vcpus: params.vcpus,
          ram_mb: params.ram_mb,
          disk_gb: params.disk_gb,
          image: image_spec,
          network: network,
          username: image_spec.username,
          ssh_keys: keys.map(&.public_key),
          hotdish_public_key: Keys.ssh_public_key,
          tailscale_auth_key: nil,
          startup_scripts: scripts,
          virt_type: Settings.string("host.virt_type"),
          firewall_rules: Firewalls::Repo.rules_for(firewalls.map(&.id)).try { |rules| rules.map(&.to_host).uniq },
          limits: limits.none? ? nil : limits,
          watchdog: Settings.bool("vm.watchdog"),
          cpu_mode: HostDefaults.cpu_mode(host.id),
          return_memory: HostDefaults.return_memory?(host.id)
        )
      end

      private def self.abort_create(vm_id : Int64) : Nil
        Hotdish.db.transaction do |conn|
          IpPool.release_in(conn, vm_id)
          conn.exec("DELETE FROM vms WHERE id = ?", vm_id)
        end
      end

      private def self.enqueue_create(host : Host, vm_id : Int64, spec : HostTypes::ProvisionSpec, address : IpPool::Address, networks : Array(PrivateNetworks::Network), actor : Audit::Actor, note : String? = nil) : Int64
        params = {"image" => spec.image.name, "address" => address.address, "vcpus" => spec.vcpus.to_s, "ram_mb" => spec.ram_mb.to_s, "disk_gb" => spec.disk_gb.to_s}
        spec.network.ipv6.try { |extra| params["ipv6"] = extra.address }
        params["extra_addresses"] = spec.network.extra.map(&.address).join(",") unless spec.network.extra.empty?
        params["private_network_ids"] = networks.map(&.id).join(",") unless networks.empty?
        enqueue_claimed("vm.create", host, vm_id, spec.name, actor, params.merge(create_extras(address, networks))) do |reporter|
          note.try { |text| reporter.log(text) }
          run_create(host, vm_id, spec, address, actor, reporter)
          join_private_networks(vm_id, networks, actor, reporter)
        end
      end

      def self.enqueue_claimed(kind : String, host : Host, vm_id : Int64, name : String, actor : Audit::Actor, params : Hash(String, String), slots : Array(Int64)? = nil, &block : Jobs::DatabaseReporter -> Nil) : Int64
        Locks.claim(host.id, name)
        begin
          Jobs.enqueue(kind, host_id: host.id, actor: actor, vm_id: vm_id, vm_name: name, params: params, subject: Jobs::Subject.vm(vm_id, name), slots: slots) do |reporter|
            begin
              block.call(reporter)
            ensure
              Locks.release(host.id, name)
            end
          end
        rescue error
          Locks.release(host.id, name)
          raise error
        end
      end

      private def self.run_create(host : Host, vm_id : Int64, spec : HostTypes::ProvisionSpec, address : IpPool::Address, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
        complete_create(vm_id, spec.name, address.id, address.address, actor, reporter) do
          key = Tailscale.auth_key_for(spec.name)
          reporter.log("no Tailscale key is set, so #{spec.name} won't join the tailnet") unless key
          network = Vlans.network_for(host, spec.network, address.vlan, reporter)
          prepare_ipv6(host, network, reporter)
          final_spec = spec.copy_with(tailscale_auth_key: key, network: network)
          uuid = host.provision(final_spec, reporter)
          Repo.find?(vm_id).try do |created|
            CachedImages.note_image_id(host.id, created.image_id)
            finish_extras(host, created, network, reporter, true)
          end
          uuid
        end
      end

      def self.complete_create(vm_id : Int64, name : String, address_id : Int64?, address : String, actor : Audit::Actor, reporter : Jobs::Reporter, & : -> String) : Nil
        uuid = yield
        Hotdish.db.writer.exec("UPDATE vms SET uuid = ?, updated_at = unixepoch() WHERE id = ?", uuid, vm_id)
        address_id.try { |id| IpPool.mark_used(id) }
        IpPool.mark_reserved_used(vm_id)
        reporter.phase("reading the VM's network info")
        Repo.find?(vm_id).try { |created| refresh_guest_info(created) }
        Repo.set_status(vm_id, "ready")
        Firewalls::Service.after_create(vm_id, reporter)
        Audit.record("vm.created", actor, name, {"uuid" => uuid, "address" => address})
      rescue error
        Repo.set_status(vm_id, "failed")
        Audit.record("vm.created", actor, name, {"error" => error.message.to_s}, Audit::Result::Failed)
        raise error
      end

      private def self.begin_removal(vm : VM, actor : Audit::Actor, kind : String, done_action : String) : Int64
        host = host_for(vm)
        previous = vm.status
        Repo.set_status(vm.id, "deleting")
        begin
          enqueue_removal(vm, host, actor, kind, done_action)
        rescue error
          Repo.set_status(vm.id, previous)
          raise error
        end
      end

      private def self.enqueue_removal(vm : VM, host : Host, actor : Audit::Actor, kind : String, done_action : String) : Int64
        enqueue_claimed(kind, host, vm.id, vm.name, actor, {} of String => String) do |reporter|
          run_removal(vm, host, actor, done_action, reporter)
        end
      end

      private def self.run_removal(vm : VM, host : Host, actor : Audit::Actor, done_action : String, reporter : Jobs::Reporter) : Nil
        begin
          drop_snapshots(host, vm, reporter)
          reporter.phase("removing the VM and its disk")
          begin
            host.remove_domain(vm.name)
          rescue Host::NotFound
            reporter.log("#{vm.name} isn't on the host anymore, nothing to remove there")
          end
          remove_tailscale_device(vm, reporter)
          forget_known_hosts(vm, reporter)
          reporter.phase("releasing its address")
          Hotdish.db.transaction do |conn|
            IpPool.release_in(conn, vm.id)
            conn.exec("DELETE FROM vms WHERE id = ?", vm.id)
          end
          Events.publish("vm:#{vm.name}", "deleted", {name: vm.name})
          Audit.record(done_action, actor, vm.name, {"host" => host.name})
          Vlans.cleanup_unused(host.id, actor)
        rescue error
          Repo.set_status(vm.id, "failed")
          Audit.record(done_action, actor, vm.name, {"error" => error.message.to_s}, Audit::Result::Failed)
          raise error
        end
      end

      private def self.drop_snapshots(host : Host, vm : VM, reporter : Jobs::Reporter) : Nil
        host.delete_all_snapshots(vm.name, reporter)
      rescue Host::NotFound
      rescue error
        Log.warn { "couldn't delete #{vm.name}'s snapshots before removing it: #{error.message}" }
        reporter.log("couldn't delete #{vm.name}'s snapshots, carrying on: #{error.message}")
      end

      private def self.remove_tailscale_device(vm : VM, reporter : Jobs::Reporter) : Nil
        client = Tailscale.client?
        return unless client
        if device_id = vm.tailscale_device_id
          client.delete_device(device_id)
          reporter.log("deleted #{vm.name}'s Tailscale device")
          return
        end
        tailscale_ip = vm.tailscale_ip
        device = client.find_by_hostname(vm.name)
        if device && tailscale_ip && device.addresses.includes?(tailscale_ip)
          client.delete_device(device.id)
          reporter.log("deleted #{vm.name}'s Tailscale device")
        elsif device
          reporter.log("there's a Tailscale device named #{vm.name} but it doesn't have this VM's address, so it was left alone")
        else
          reporter.log("no Tailscale device named #{vm.name} to delete")
        end
      rescue error
        reporter.log("couldn't delete #{vm.name}'s Tailscale device: #{error.message}")
      end

      private def self.forget_known_hosts(vm : VM, reporter : Jobs::Reporter) : Nil
        path = Keys.known_hosts_path
        return unless File.exists?(path)
        ([vm.tailscale_ip] + Repo.addresses(vm.id).map(&.address)).compact.uniq.each do |address|
          Shell.run("ssh-keygen", ["-R", address, "-f", path])
        end
        File.delete?("#{path}.old")
      rescue error
        reporter.log("couldn't clean #{vm.name} out of known_hosts: #{error.message}")
      end
    end
  end
end
