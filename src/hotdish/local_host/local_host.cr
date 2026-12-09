require "socket"
require "file_utils"
require "../host"
require "../paths"
require "../shell"
require "./virsh"
require "./parsers"
require "./cloud_init"
require "./guest_agent"
require "./host_sampler"
require "./hardware"
require "./domain_sampler"
require "./serial_session"
require "./streamer"
require "./image_fetcher"
require "./virt_install"
require "./snapshots"
require "../backups/checkpoints"
require "./isos"
require "./images"
require "./nwfilter"
require "./tuning"
require "./vm_config"
require "./crash_watch"
require "./traffic_control"
require "./rescue"
require "./data_disks"
require "../runtime"
require "../realtime/backend"
require "../realtime/root_shell"
require "./move"
require "./import"
require "./panel"

module Hotdish
  class LocalHost < Host
    Log = ::Log.for("local_host")

    GIB                 = 1024_i64 * 1024 * 1024
    ONLINE_CACHE        = 5.seconds
    CONSOLE_READ_LIMIT  = 256 * 1024
    KVM_AGENT_TIMEOUT   = 5.minutes
    TCG_AGENT_TIMEOUT   = 45.minutes
    MAX_DOMAIN_RESTARTS = 3
    HELPER_TIMEOUT      = 60.seconds
    GUEST_GRACE         = 30.seconds
    TAILSCALE_KEY_PATH  = "/root/.hotdish-ts-key"
    VLAN_TIMEOUT        = 3.minutes
    VLAN_RANGE          = 1..4094
    BRIDGE_NAME         = /\A[A-Za-z0-9_-][A-Za-z0-9_.-]{0,14}\z/

    property sudo : Array(String) = ["sudo", "-n"]
    property poll_interval : Time::Span = 3.seconds
    property progress_interval : Time::Span = 15.seconds
    property cloud_init_timeout : Time::Span = 30.minutes
    property script_timeout : Time::Span = 30.minutes
    property kvm_device : String = "/dev/kvm"
    property agent_wait_override : Time::Span? = nil
    property backup_pipeline : Proc(HostTypes::BackupRequest, Jobs::Reporter, HostTypes::BackupResult) = ->(request : HostTypes::BackupRequest, reporter : Jobs::Reporter) { Backups::LocalPipeline.backup(request, reporter) }
    property restore_pipeline : Proc(HostTypes::RestoreRequest, Jobs::Reporter, Nil) = ->(request : HostTypes::RestoreRequest, reporter : Jobs::Reporter) { Backups::LocalPipeline.restore(request, reporter) }
    property skip_ip_filter : Bool = ENV["HOTDISH_SKIP_NWFILTER"]? == "1"
    property bridge_filter_switch : String = "/proc/sys/net/bridge/bridge-nf-call-iptables"
    property bridge_filter6_switch : String = "/proc/sys/net/bridge/bridge-nf-call-ip6tables"
    property forward6_dir : String = "/etc/hotdish/vm6"
    property os_release_path : String = "/etc/os-release"
    property kernel_modules_dir : String = "/lib/modules"
    getter proc_root : String = "/proc"
    getter agent : GuestAgent = GuestAgent.new
    getter host_sampler : HostSampler = HostSampler.new
    getter hardware_probe : HardwareProbe = HardwareProbe.new
    getter domain_sampler : DomainSampler = DomainSampler.new
    getter image_fetcher : ImageFetcher = ImageFetcher.new

    @online = false
    @online_checked_at : Time::Instant? = nil
    @online_mutex = Mutex.new
    @disk_sizes = {} of String => {Time, Int64}
    @disk_mutex = Mutex.new
    @pending_growth = Set(String).new
    @growth_mutex = Mutex.new

    def proc_root=(value : String) : String
      @proc_root = value
      host_sampler.proc_root = value
      hardware_probe.proc_root = value
      value
    end

    def self.agent_timeout(virt_type : String) : Time::Span
      virt_type == "kvm" ? KVM_AGENT_TIMEOUT : TCG_AGENT_TIMEOUT
    end

    def resolve_virt_type(value : String) : String
      case value
      when "kvm", "qemu" then value
      when "auto", ""    then File.exists?(kvm_device) ? "kvm" : "qemu"
      else                    raise Error.new("#{value} isn't a virt type, use kvm, qemu or auto")
      end
    end

    def online? : Bool
      @online_mutex.synchronize do
        checked = @online_checked_at
        return @online if checked && Time.instant - checked < ONLINE_CACHE
      end
      reachable = Virsh.run(["uri"], timeout: Virsh::QUICK).success?
      @online_mutex.synchronize do
        @online = reachable
        @online_checked_at = Time.instant
      end
      reachable
    end

    def list_domains : Array(HostTypes::DomainInfo)
      names = Parsers::DomainList.parse(Virsh.run!(["list", "--all", "--name"], timeout: Virsh::QUICK).stdout)
      names.compact_map { |name| domain(name) }
    end

    def domain(name : String) : HostTypes::DomainInfo?
      result = Virsh.run(["dominfo", name], timeout: Virsh::QUICK)
      unless result.success?
        return if Virsh.not_found?(result.stderr)
        raise Virsh.failure(result)
      end
      info = Parsers::Dominfo.parse(result.stdout)
      macs = Parsers::Domiflist.macs(Virsh.run(["domiflist", name], timeout: Virsh::QUICK).stdout)
      Parsers::Dominfo.to_domain_info(info, macs)
    end

    def adopt_info(name : String) : HostTypes::DomainInfo
      domain(name) || raise NotFound.new("no VM named #{name} on #{@name}")
    end

    def provision(spec : HostTypes::ProvisionSpec, reporter : Jobs::Reporter) : String
      name = spec.name
      spec = with_known_osinfo(spec, reporter)
      virt_type = resolve_virt_type(spec.virt_type)
      VirtInstall.cpu_mode(virt_type, spec.cpu_mode)
      rendered = CloudInit.render(spec)
      raise Error.new("#{@name} already has a VM named #{name}") if domain(name)
      disk = Paths.disk(name)
      raise Error.new("#{disk} already exists, so #{name} can't be created on #{@name}") if File.exists?(disk)
      check_shaping!(spec.limits)
      check_kept_data_disks!(spec)
      seed_dir = File.join(Paths.seeds, name)
      Dir.mkdir_p(Paths.disks)
      Dir.mkdir_p(Paths.console_logs)
      make_seed_dirs(seed_dir)

      ensure_image(spec.image, reporter)
      reporter.phase("preparing disk")
      Shell.run!("qemu-img", ["convert", "-O", "qcow2", spec.image.path, disk], timeout: 30.minutes)
      Shell.run!("qemu-img", ["resize", disk, "#{spec.disk_gb}G"], timeout: 5.minutes)
      reporter.check_cancelled!

      reporter.phase("writing the cloud-init settings")
      seed = write_seed(rendered, seed_dir)
      reporter.check_cancelled!

      reporter.phase("creating the VM on #{virt_type}")
      begin
        result = Shell.run!("virt-install", VirtInstall.args(spec, virt_type, disk, seed, Paths.console_log(name)), timeout: 10.minutes)
      rescue error : Exception
        FileUtils.rm_rf(seed_dir)
        raise error
      end
      result.stdout.lines.map(&.strip).reject(&.empty?).each { |line| reporter.log(line) }

      begin
        reporter.check_cancelled!
        apply_new_limits(spec, reporter)
        if rules = spec.firewall_rules
          reporter.phase("applying the firewall")
          begin
            set_firewall(name, spec.network.mac, spec.network.addresses, rules)
          rescue error : Host::Error
            reporter.log("couldn't apply the firewall, so #{name} has the basic traffic filter for now: #{error.message}")
            set_ip_filter(name, spec.network.mac, spec.network.addresses)
          end
        else
          reporter.phase("locking the VM to its address")
          set_ip_filter(name, spec.network.mac, spec.network.addresses)
        end
        reporter.check_cancelled!

        reporter.phase("waiting for guest agent")
        wait_for_agent(name, virt_type, reporter)
        wait_for_exec(name, reporter) if spec.image.unlock_guest_agent

        reporter.phase("waiting for cloud-init")
        wait_for_cloud_init(name, reporter)
        detach_seed(name, seed_dir, reporter)
        reporter.check_cancelled!

        run_post_boot(spec, reporter)
      rescue error : Exception
        Virsh.run(["autostart", "--disable", name])
        raise error
      end

      Virsh.run!(["autostart", name])
      Virsh.run!(["domuuid", name], timeout: Virsh::QUICK).stdout.strip
    end

    def power(name : String, action : HostTypes::PowerAction) : Nil
      case action
      in .start?
        result = Virsh.run(["start", name])
        raise Virsh.failure(result) unless result.success? || result.stderr.includes?("Domain is already active")
        spawn { run_pending_growth(name) } if growth_pending?(name)
      in .shutdown?
        ignoring_not_running(Virsh.run(["shutdown", name]))
      in .force_off?
        ignoring_not_running(Virsh.run(["destroy", name]))
      in .reboot?
        Virsh.run!(["reboot", name])
      end
    end

    def set_resources(name : String, vcpus : Int32?, ram_mb : Int64?) : Nil
      return unless vcpus || ram_mb
      xml = Virsh.run!(["dumpxml", "--inactive", name], timeout: Virsh::QUICK).stdout
      if vcpus
        raise Error.new("a VM needs at least 1 vCPU") if vcpus < 1
        current_max = Parsers::DomainXml.vcpus(xml).try(&.maximum) || 0_i64
        if vcpus < current_max
          Virsh.run!(["setvcpus", name, vcpus.to_s, "--config"])
          Virsh.run!(["setvcpus", name, vcpus.to_s, "--config", "--maximum"])
        else
          Virsh.run!(["setvcpus", name, vcpus.to_s, "--config", "--maximum"])
          Virsh.run!(["setvcpus", name, vcpus.to_s, "--config"])
        end
        set_cpu_weight(name, vcpus)
      end
      if ram_mb
        raise Error.new("a VM needs at least 128 MB of memory") if ram_mb < 128
        kib = (ram_mb * 1024).to_s
        current_max_kb = Parsers::DomainXml.memory_kb(xml).try(&.maximum) || 0_i64
        if ram_mb * 1024 < current_max_kb
          Virsh.run!(["setmem", name, kib, "--config"])
          Virsh.run!(["setmaxmem", name, kib, "--config"])
        else
          Virsh.run!(["setmaxmem", name, kib, "--config"])
          Virsh.run!(["setmem", name, kib, "--config"])
        end
      end
    end

    def grow_disk(name : String, disk_gb : Int64) : Nil
      path = Paths.disk(name)
      raise Error.new("#{name} has no disk at #{path}") unless File.exists?(path)
      up = domain_up?(name)
      reclaim_disks(name) unless up
      wanted = disk_gb * GIB
      current = virtual_size(path, force: true)
      raise Error.new("disks can only grow, #{name} is #{current // GIB} GB and you asked for #{disk_gb} GB") if wanted < current
      return if wanted == current
      Backups::Checkpoints.invalidate(name, "the disk was resized")
      if up
        rows = Parsers::Domblklist.parse(Virsh.run!(["domblklist", name, "--details"], timeout: Virsh::QUICK).stdout)
        target = Parsers::Domblklist.disk_target(rows, path) || raise Error.new("couldn't find the disk device of #{name}")
        Virsh.run!(["blockresize", name, target, (wanted // 1024).to_s])
        @disk_mutex.synchronize { @disk_sizes.delete(path) }
        if agent.ping(name)
          grow_guest_filesystem(name)
        else
          mark_growth_pending(name)
        end
      else
        Shell.run!("qemu-img", ["resize", path, wanted.to_s], timeout: 5.minutes)
        @disk_mutex.synchronize { @disk_sizes.delete(path) }
        mark_growth_pending(name)
      end
    end

    def run_pending_growth(name : String, wait : Time::Span = 5.minutes) : Nil
      return unless growth_pending?(name)
      started = Time.instant
      until agent.ping(name)
        return if Time.instant - started >= wait || Runtime.stopping?
        sleep poll_interval
      end
      grow_guest_filesystem(name)
    end

    def growth_pending?(name : String) : Bool
      @growth_mutex.synchronize { @pending_growth.includes?(name) }
    end

    def remove_domain(name : String) : Nil
      remove_domain_and_disks(name, keep_data_disks: false)
    end

    def remove_domain_keeping_data_disks(name : String) : Nil
      remove_domain_and_disks(name, keep_data_disks: true)
    end

    private def remove_domain_and_disks(name : String, keep_data_disks : Bool) : Nil
      ignoring_missing(Virsh.run(["destroy", name]))
      sources = disk_sources(name)
      result = Virsh.run(["undefine", name, "--nvram", "--managed-save", "--snapshots-metadata", "--checkpoints-metadata"])
      unless result.success?
        if Virsh.not_found?(result.stderr)
        elsif result.stderr.includes?("nvram") || result.stderr.includes?("unsupported") || result.stderr.includes?("invalid argument")
          fallback = Virsh.run(["undefine", name, "--managed-save", "--snapshots-metadata", "--checkpoints-metadata"])
          raise Virsh.failure(fallback) unless fallback.success? || Virsh.not_found?(fallback.stderr)
        else
          raise Virsh.failure(result)
        end
      end
      remove_firewall_filter(name)
      Backups::Checkpoints.forget(name)
      data = data_disk_files(name)
      owned = ([Paths.disk(name)] + sources + data).uniq
      owned.reject! { |source| data.includes?(source) || data_disk_file?(name, source) } if keep_data_disks
      owned.each do |source|
        if inside_disks?(source)
          File.delete?(source)
          @disk_mutex.synchronize { @disk_sizes.delete(source) }
        else
          Log.warn { "not deleting #{source} for #{name}, it's outside #{Paths.disks}" }
        end
      end
      begin
        File.delete?(Paths.console_log(name))
      rescue error : File::Error
        Log.info { "couldn't delete the console log for #{name}, libvirt owns it: #{error.message}" }
      end
      FileUtils.rm_rf(File.join(Paths.seeds, name))
      FileUtils.rm_rf(RescueState.dir(name))
      @growth_mutex.synchronize { @pending_growth.delete(name) }
    end

    def set_ip_filter(name : String, mac : String, addresses : Array(String)) : Nil
      if skip_ip_filter
        Log.warn { "skipping the traffic filter for #{name}, filtering is switched off on this host" }
        return
      end
      xml = Virsh.run!(["dumpxml", "--inactive", name], timeout: Virsh::QUICK).stdout
      check_filter_addresses!(addresses)
      current = Parsers::DomainXml.find_interface(xml, mac)
      base = Nwfilter.base_for(addresses)
      ensure_base_filters(base)
      if Nwfilter.ours?(current.try(&.filter), name)
        filter = Nwfilter.name_for(name)
        rebase_firewall(filter, base, addresses)
      else
        filter = base
      end
      point_interface(name, xml, mac, filter, addresses)
      if filter != base && (addresses.any?(&.includes?(':')) || forward6_held?(name))
        existing = Virsh.run(["nwfilter-dumpxml", filter], timeout: Virsh::QUICK)
        sync_forward6(name, addresses, existing.success? ? Nwfilter.rules_of(existing.stdout) : nil)
      end
    end

    def ipv6? : Bool
      true
    end

    def prepare_ipv6(bridge : String, routed : Array(String)) : Nil
      return if routed.empty?
      raise Error.new("#{bridge} isn't a valid bridge name") unless bridge.matches?(BRIDGE_NAME)
      routed.each { |address| raise Error.new("#{address} isn't a valid IPv6 address") unless Socket::IPAddress.valid_v6?(address) }
      command, args = privileged(["ipv6-routed", bridge] + routed)
      result = Shell.run(command, args, timeout: HELPER_TIMEOUT)
      return if result.success?
      raise Error.new(result.stderr.strip.lines.last?.try(&.lchop("hotdish-helper: ")).presence || "couldn't set up routed IPv6 on #{bridge}")
    end

    private def rebase_firewall(filter : String, base : String, addresses : Array(String)) : Nil
      existing = Virsh.run(["nwfilter-dumpxml", filter], timeout: Virsh::QUICK)
      return unless existing.success?
      current = Nwfilter.base_of(existing.stdout)
      return unless Nwfilter.base?(current)
      return if current == base && (base == Nwfilter::BASE || existing.stdout.includes?("all-ipv6"))
      check_bridge_filtering!(addresses)
      Virsh.run!(["nwfilter-define", "/dev/stdin"], input: Nwfilter.rebase(existing.stdout, base), timeout: Virsh::QUICK)
    end

    private def ensure_base_filters(base : String) : Nil
      return if base == Nwfilter::BASE
      define_filter(Nwfilter::V6_GUARD) { |uuid| Nwfilter.guard_xml(uuid) }
      define_filter(base) { |uuid| Nwfilter.base_xml(base, uuid) }
    end

    private def define_filter(filter : String, & : String? -> String) : Nil
      existing = Virsh.run(["nwfilter-dumpxml", filter], timeout: Virsh::QUICK)
      uuid = existing.success? ? Nwfilter.uuid(existing.stdout) : nil
      Virsh.run!(["nwfilter-define", "/dev/stdin"], input: yield(uuid), timeout: Virsh::QUICK)
    end

    def set_firewall(name : String, mac : String, addresses : Array(String), rules : Array(HostTypes::FirewallRule)?) : Nil
      if skip_ip_filter
        Log.warn { "skipping the firewall for #{name}, filtering is switched off on this host" }
        return
      end
      filter = Nwfilter.name_for(name)
      check_filter_addresses!(addresses)
      rules.try { |list| Nwfilter.validate!(list) }
      xml = Virsh.run!(["dumpxml", "--inactive", name], timeout: Virsh::QUICK).stdout
      current = Parsers::DomainXml.find_interface(xml, mac) || raise Error.new("#{name} has no network interface with MAC #{mac}")
      held = current.filter_ips.empty? ? addresses : current.filter_ips
      base = Nwfilter.base_for(held)
      unless rules
        unless current.filter == base && !current.filter_ips.empty?
          ensure_base_filters(base)
          point_interface(name, xml, mac, base, held)
        end
        undefine_firewall(filter)
        sync_forward6(name, held, nil)
        return
      end
      check_bridge_filtering!(held)
      ensure_base_filters(base)
      existing = Virsh.run(["nwfilter-dumpxml", filter], timeout: Virsh::QUICK)
      uuid = existing.success? ? Nwfilter.uuid(existing.stdout) : nil
      Virsh.run!(["nwfilter-define", "/dev/stdin"], input: Nwfilter.render(filter, rules, uuid, base), timeout: Virsh::QUICK)
      point_interface(name, xml, mac, filter, held) unless current.filter == filter && !current.filter_ips.empty?
      sync_forward6(name, held, rules)
    end

    private def forward6_held?(name : String) : Bool
      File.exists?(File.join(forward6_dir, "#{name}.nft"))
    end

    private def sync_forward6(name : String, addresses : Array(String), rules : Array(HostTypes::FirewallRule)?) : Nil
      v6 = addresses.select(&.includes?(':'))
      args = if rules && !v6.empty?
               ["vm6-firewall", "set", name, v6.join(',')] + Nwfilter.forward_rules(rules)
             elsif forward6_held?(name)
               ["vm6-firewall", "clear", name]
             end
      return unless args
      command, argv = privileged(args)
      result = Shell.run(command, argv, timeout: HELPER_TIMEOUT)
      return if result.success?
      raise Error.new(result.stderr.strip.lines.last?.try(&.lchop("hotdish-helper: ")).presence || "couldn't set the IPv6 firewall for #{name}")
    end

    private def remove_firewall_filter(name : String) : Nil
      undefine_firewall(Nwfilter.name_for(name))
      sync_forward6(name, [] of String, nil)
    rescue error : Host::Error
      Log.warn { "couldn't remove the firewall filter for #{name}: #{error.message}" }
    end

    private def check_filter_addresses!(addresses : Array(String)) : Nil
      raise Error.new("a traffic filter needs at least one IP address") if addresses.empty?
      addresses.each { |address| raise Error.new("#{address} isn't a valid filter address") unless Socket::IPAddress.valid?(address) }
    end

    private def point_interface(name : String, xml : String, mac : String, filter : String, addresses : Array(String)) : Nil
      device = Parsers::DomainXml.with_filter(xml, mac, filter, addresses) || raise Error.new("#{name} has no network interface with MAC #{mac}")
      flags = domain_up?(name) ? ["--config", "--live"] : ["--config"]
      Virsh.run!(["update-device", name, "/dev/stdin"] + flags, input: device)
    end

    private def undefine_firewall(filter : String) : Nil
      result = Virsh.run(["nwfilter-undefine", filter], timeout: Virsh::QUICK)
      return if result.success? || filter_missing?(result.stderr)
      raise Virsh.failure(result)
    end

    private def filter_missing?(text : String) : Bool
      text.includes?("no nwfilter with matching name") || text.includes?("Network filter not found")
    end

    private def check_bridge_filtering!(addresses : Array(String) = [] of String) : Nil
      unless switch_on?(bridge_filter_switch)
        raise Error.new("VM firewalls are off on #{@name}. Turn them on under Hosts, #{@name}, Security first. They send every VM's traffic on #{@name} through the host firewall, which is why they're off until you ask for them")
      end
      return unless addresses.any?(&.includes?(':'))
      return if switch_on?(bridge_filter6_switch)
      raise Error.new("#{@name} can't enforce firewalls on IPv6 because IPv6 bridge filtering is off. Update hotdish on #{@name} first. If it's already up to date, Docker or a host firewall drops forwarded IPv6 traffic there")
    end

    private def switch_on?(path : String) : Bool
      File.read(path).strip == "1"
    rescue File::Error
      false
    end

    def ensure_private_network(key : String) : Nil
      bridge = private_bridge(key)
      info = Virsh.run(["net-info", key], timeout: Virsh::QUICK)
      unless info.success?
        raise Virsh.failure(info) unless network_missing?(info.stderr)
        xml = XML.build(indent: "  ") do |builder|
          builder.element("network") do
            builder.element("name") { builder.text(key) }
            builder.element("bridge", name: bridge, stp: "on", delay: "0")
          end
        end
        Virsh.run!(["net-define", "/dev/stdin"], input: xml, timeout: Virsh::QUICK)
        info = Virsh.run!(["net-info", key], timeout: Virsh::QUICK)
      end
      fields = private_network_fields(info.stdout)
      Virsh.run!(["net-autostart", key], timeout: Virsh::QUICK) unless fields["autostart"]? == "yes"
      Virsh.run!(["net-start", key], timeout: Virsh::QUICK) unless fields["active"]? == "yes"
    end

    def remove_private_network(key : String) : Nil
      private_bridge(key)
      destroy = Virsh.run(["net-destroy", key], timeout: Virsh::QUICK)
      unless destroy.success? || network_missing?(destroy.stderr) || destroy.stderr.includes?("is not active")
        raise Virsh.failure(destroy)
      end
      undefine = Virsh.run(["net-undefine", key], timeout: Virsh::QUICK)
      raise Virsh.failure(undefine) unless undefine.success? || network_missing?(undefine.stderr)
    end

    def attach_private_nic(name : String, key : String, mac : String) : Nil
      private_bridge(key)
      address = private_mac(mac)
      return if domain_macs(name, inactive: true).includes?(address)
      flags = domain_up?(name) ? ["--config", "--live"] : ["--config"]
      Virsh.run!(["attach-interface", name, "network", key, "--model", "virtio", "--mac", address] + flags, timeout: Virsh::QUICK)
    end

    def detach_private_nic(name : String, mac : String) : Nil
      address = private_mac(mac)
      configured = domain_macs(name, inactive: true).includes?(address)
      live = domain_up?(name) && domain_macs(name, inactive: false).includes?(address)
      return unless configured || live
      flags = [] of String
      flags << "--config" if configured
      flags << "--live" if live
      result = Virsh.run(["detach-interface", name, "network", "--mac", address] + flags, timeout: Virsh::QUICK)
      return if result.success? || result.stderr.includes?("no device found") || result.stderr.includes?("not found")
      raise Virsh.failure(result)
    end

    def agent_ping(name : String) : Bool
      agent.ping(name)
    end

    def exec(name : String, argv : Array(String), input : String? = nil, timeout : Time::Span = 60.seconds) : HostTypes::ExecResult
      agent.exec(name, argv, input, timeout)
    end

    def guest_filesystems(name : String) : Array(HostTypes::GuestFilesystem)?
      agent.filesystems(name)
    end

    def vm_disk_usage : Array(HostTypes::VmDiskUsage)
      names = Parsers::DomainList.parse(Virsh.run!(["list", "--all", "--name"], timeout: Virsh::QUICK).stdout)
      files = names.to_h { |name| {name, vm_files(name)} }
      paths = files.values.flatten
      return [] of HostTypes::VmDiskUsage if paths.empty?
      sizes = Parsers::Du.parse(Shell.run("du", ["-B1", "--"] + paths, env: {"LC_ALL" => "C"}, timeout: 30.seconds).stdout)
      files.compact_map do |name, owned|
        known = owned.compact_map { |path| sizes[path]? }
        next if known.empty?
        HostTypes::VmDiskUsage.new(name, known.sum)
      end
    end

    def write_file(name : String, path : String, content : String, mode : Int32 = 0o644) : Nil
      agent.write_file(name, path, content, mode)
    end

    def sets_vm_passwords? : Bool
      true
    end

    def set_user_password(name : String, user : String, password_hash : String?) : Nil
      raise Error.new("#{user} isn't a valid username") unless CloudInit::USERNAME_PATTERN.matches?(user)
      if hash = password_hash
        raise Error.new("that password hash isn't in crypt format") unless CloudInit::PASSWORD_HASH_PATTERN.matches?(hash)
        agent.set_user_password(name, user, hash)
      else
        result = agent.exec(name, ["usermod", "-p", "!", user], timeout: 30.seconds)
        return if result.success?
        raise Error.new("couldn't lock the password for #{user} on #{name}: #{result.stderr.strip.presence || "exit #{result.exit_code}"}")
      end
    end

    def guest_interfaces(name : String) : Array(HostTypes::GuestInterface)
      result = Virsh.run(["domifaddr", name, "--source", "agent"], timeout: Virsh::QUICK)
      unless result.success?
        detail = result.stderr
        raise AgentUnavailable.new("the guest agent on #{name} isn't answering") if detail.includes?("agent") || detail.includes?("not running")
        raise Virsh.failure(result)
      end
      Parsers::Domifaddr.parse(result.stdout)
    end

    def host_stats : HostTypes::HostStats
      host_sampler.sample(libvirtd_up?)
    end

    def domain_stats : Array(HostTypes::DomainStats)
      args = ["domstats", "--raw", "--state", "--cpu-total", "--balloon", "--vcpu", "--interface", "--block"]
      with_crashes(domain_sampler.sample(Virsh.run!(args, timeout: Virsh::QUICK).stdout))
    end

    def capacity : HostTypes::Capacity
      storage_total, storage_free = disk_sizes(Paths.host)
      _, scratch_free = disk_sizes(Paths.scratch)
      memory = Parsers::ProcFs.memory(File.read(File.join(proc_root, "meminfo")))
      domains = list_domains
      HostTypes::Capacity.new(
        storage_path: Paths.host,
        disk_total_bytes: storage_total,
        disk_free_bytes: storage_free,
        disk_allocated_virtual_bytes: domains.sum(0_i64) { |info| allocated_virtual_bytes(info.name) },
        memory_total_mb: memory.total_kb // 1024,
        memory_allocated_mb: domains.sum(0_i64, &.max_memory_kb) // 1024,
        cpu_count: cpu_count,
        vcpus_allocated: domains.sum(0, &.vcpus),
        scratch_free_bytes: scratch_free,
        cpu_model: read_fact { Parsers::HostFacts.cpu_model(File.read(File.join(proc_root, "cpuinfo"))) },
        os_name: read_fact { Parsers::HostFacts.os_name(File.read(os_release_path)) },
        kernel_running: read_fact { File.read(File.join(proc_root, "sys", "kernel", "osrelease")).strip.presence },
        kernel_installed: read_fact { Parsers::HostFacts.newest_kernel(Dir.children(kernel_modules_dir)) }
      )
    end

    def hardware : HostTypes::Hardware?
      hardware_probe.kvm_device = kvm_device
      hardware_probe.probe
    end

    private def read_fact(& : -> String?) : String?
      yield
    rescue File::Error
      nil
    end

    def backup_chains? : Bool
      true
    end

    def backup(request : HostTypes::BackupRequest, reporter : Jobs::Reporter) : HostTypes::BackupResult
      backup_pipeline.call(request, reporter)
    end

    def restore(request : HostTypes::RestoreRequest, reporter : Jobs::Reporter) : Nil
      drop_snapshots_before_restore(request, reporter) if request.mode.in_place?
      restore_pipeline.call(request, reporter)
    end

    def cancel_domain_job(name : String) : Nil
      result = Virsh.run(["domjobabort", name], timeout: Virsh::QUICK)
      return if result.success? || result.stderr.includes?("no job is active")
      raise Virsh.failure(result)
    end

    def refresh_image(image : HostTypes::ImageSpec, source_url : String, checksum_url : String, reporter : Jobs::Reporter) : String
      image_fetcher.fetch(image, source_url, checksum_url, reporter)
    end

    def console_log(name : String, bytes : Int32 = 65536) : String
      count = bytes.clamp(1, 4 * 1024 * 1024)
      data, _ = console_chunk(name, -count.to_i64, count) || return ""
      String.new(data).scrub
    end

    def console_read(name : String, offset : Int64) : {String, Int64}
      if offset < 0
        count = Math.min(-offset, CONSOLE_READ_LIMIT.to_i64)
        data, size = console_chunk(name, -count, CONSOLE_READ_LIMIT) || return {"", 0_i64}
        complete = complete_utf8_length(data)
        return {String.new(data[0, complete]).scrub, size - (data.size - complete)}
      end
      data, size = console_chunk(name, offset, CONSOLE_READ_LIMIT) || return {"", 0_i64}
      if offset > size
        offset = 0_i64
        data, size = console_chunk(name, 0_i64, CONSOLE_READ_LIMIT) || return {"", 0_i64}
      end
      complete = complete_utf8_length(data)
      {String.new(data[0, complete]).scrub, offset + complete}
    end

    def open_serial(name : String) : IO
      SerialSession.open("setsid", ["--ctty", "--wait", "virsh", "-c", Virsh::CONNECT_URI, "console", "--force", name])
    end

    def open_vnc(name : String) : IO
      result = Virsh.run(["vncdisplay", name], timeout: Virsh::QUICK)
      raise Error.new("#{name} has no VNC display: #{result.stderr.strip}") unless result.success?
      port = Parsers::Vncdisplay.parse(result.stdout) || raise Error.new("#{name} has no VNC display")
      TCPSocket.new("127.0.0.1", port, connect_timeout: 5.seconds)
    rescue error : Socket::Error | IO::Error
      raise Error.new("couldn't reach the VNC console for #{name}: #{error.message}")
    end

    def pending_updates : HostTypes::PendingUpdates
      Parsers::Helper.pending_updates(helper("pending-updates").stdout)
    end

    def apt_upgrade(reporter : Jobs::Reporter) : Nil
      reporter.phase("running apt upgrade")
      command, args = privileged(["apt-upgrade"])
      code = Streamer.run(command, args, reporter, cancellable: false)
      raise Error.new("apt upgrade exited with code #{code}") unless code == 0
    end

    def reboot_host : Nil
      helper("reboot")
    end

    def smart : Array(HostTypes::SmartReport)
      Parsers::Helper.smart(helper("smart").stdout)
    end

    def tailscale_ssh : String
      tailscale_ssh_helper("status")
    end

    def set_tailscale_ssh(on : Bool) : String
      tailscale_ssh_helper(on ? "on" : "off")
    end

    def harden(action : String) : String
      raise Error.new("#{action} isn't a hardening step") unless action.in?("apply", "confirm", "undo")
      command, args = privileged(["harden", action])
      result = Shell.run(command, args, timeout: 10.minutes)
      raise Error.new(result.stderr.strip.lchop("hotdish-helper: ").presence || "the hardening step didn't run") unless result.success?
      result.stdout.strip
    end

    def harden_apply(choices : HostHardening::Choices) : String
      write_hardening_options(choices)
      harden("apply")
    end

    def hardening(choices : HostHardening::Choices) : Array(HostTypes::HardeningCheck)
      write_hardening_options(choices)
      hardening
    end

    def hardening_choices? : Bool
      true
    end

    def self.hardening_options_path : String
      File.join(Paths.host, "hardening-options")
    end

    private def write_hardening_options(choices : HostHardening::Choices) : Nil
      choices.validate!
      path = LocalHost.hardening_options_path
      staged = "#{path}.new"
      Dir.mkdir_p(Paths.host)
      File.delete?(staged)
      File.write(staged, choices.to_options, perm: 0o644)
      File.rename(staged, path)
    rescue error : HostHardening::ChoiceError
      raise Error.new(error.message || "those hardening choices don't work together")
    rescue error : File::Error
      raise Error.new("couldn't save the hardening choices for the helper: #{error.message}")
    end

    def vm_firewalls : String
      vm_firewalls_helper("status")
    end

    def set_vm_firewalls(on : Bool) : String
      vm_firewalls_helper(on ? "on" : "off")
    end

    private def vm_firewalls_helper(action : String) : String
      command, args = privileged(["vm-firewalls", action])
      result = Shell.run(command, args, timeout: HELPER_TIMEOUT)
      raise Error.new(result.stderr.strip.lines.last?.try(&.lchop("hotdish-helper: ")).presence || "VM firewalls couldn't be changed") unless result.success?
      result.stdout.strip.lines.last? || ""
    end

    private def tailscale_ssh_helper(action : String) : String
      command, args = privileged(["tailscale-ssh", action])
      result = Shell.run(command, args, timeout: HELPER_TIMEOUT)
      raise Error.new(result.stderr.strip.lchop("hotdish-helper: ").presence || "Tailscale SSH couldn't be changed") unless result.success?
      result.stdout.strip
    end

    def ensure_vlan_bridge(bridge : String, vlan : Int32) : String
      raise Error.new("VLAN #{vlan} is out of range, use 1 to 4094") unless VLAN_RANGE.includes?(vlan)
      raise Error.new("#{bridge} isn't a valid bridge name") unless bridge.matches?(BRIDGE_NAME)
      command, args = privileged(["vlan-bridge", bridge, vlan.to_s])
      result = Shell.run(command, args, timeout: VLAN_TIMEOUT)
      raise Error.new(result.stderr.strip.lines.last?.try(&.lchop("hotdish-helper: ")).presence || "couldn't set up VLAN #{vlan}") unless result.success?
      name = result.stdout.strip.lines.last?.try(&.strip) || ""
      raise Error.new("the helper didn't say which bridge VLAN #{vlan} uses") unless name.matches?(/\Ahdbr\d{1,4}\z/)
      name
    end

    def remove_vlan_bridge(vlan : Int32) : Nil
      raise Error.new("VLAN #{vlan} is out of range, use 1 to 4094") unless VLAN_RANGE.includes?(vlan)
      command, args = privileged(["vlan-bridge-remove", vlan.to_s])
      result = Shell.run(command, args, timeout: VLAN_TIMEOUT)
      raise Error.new(result.stderr.strip.lines.last?.try(&.lchop("hotdish-helper: ")).presence || "couldn't remove VLAN #{vlan}") unless result.success?
    end

    def open_root_shell(cols : Int32, rows : Int32) : Realtime::Backend
      Realtime::PtyBackend.new(Realtime::RootShell.spawn(cols, rows, Realtime::RootShell.argv(sudo)))
    rescue error : Realtime::Pty::SpawnError
      raise Error.new("couldn't start a root shell: #{error.message}")
    end

    def hardening : Array(HostTypes::HardeningCheck)
      Parsers::Helper.hardening(helper("harden-check").stdout)
    end

    def journal(lines : Int32 = 500) : String
      count = lines.clamp(1, 10_000)
      Shell.run!("journalctl", ["-u", "hotdish", "-n", count.to_s, "--no-pager", "-o", "short-iso"], timeout: 30.seconds).stdout
    end

    private def drop_snapshots_before_restore(request : HostTypes::RestoreRequest, reporter : Jobs::Reporter) : Nil
      delete_all_snapshots(request.target_vm_name, reporter)
    rescue NotFound
    end

    private def private_bridge(key : String) : String
      raise Error.new("#{key} isn't a valid private network key") unless key.matches?(/\Ahd-priv-\d+\z/)
      "hdp#{key.lchop("hd-priv-")}"
    end

    private def private_mac(mac : String) : String
      raise Error.new("#{mac} isn't a valid MAC address") unless Parsers::Domiflist::MAC.matches?(mac)
      mac.downcase
    end

    private def network_missing?(text : String) : Bool
      text.includes?("failed to get network") || text.includes?("Network not found")
    end

    private def private_network_fields(text : String) : Hash(String, String)
      fields = {} of String => String
      text.each_line do |line|
        key, separator, value = line.partition(":")
        fields[key.strip.downcase] = value.strip.downcase unless separator.empty?
      end
      fields
    end

    private def domain_macs(name : String, inactive : Bool) : Array(String)
      args = ["domiflist", name]
      args << "--inactive" if inactive
      Parsers::Domiflist.macs(Virsh.run!(args, timeout: Virsh::QUICK).stdout)
    end

    private def make_seed_dirs(seed_dir : String) : Nil
      Dir.mkdir_p(Paths.seeds, 0o711)
      File.chmod(Paths.seeds, 0o711)
      Dir.mkdir_p(seed_dir, 0o711)
      File.chmod(seed_dir, 0o711)
    end

    private def write_seed(rendered : CloudInit::Rendered, seed_dir : String) : String
      user_data = File.join(seed_dir, "user-data")
      meta_data = File.join(seed_dir, "meta-data")
      network_config = File.join(seed_dir, "network-config")
      iso = File.join(seed_dir, "seed.iso")
      File.write(user_data, rendered[:user_data], perm: 0o600)
      File.write(meta_data, rendered[:meta_data], perm: 0o600)
      File.write(network_config, rendered[:network_config], perm: 0o600)
      Shell.run!("cloud-localds", ["--network-config=#{network_config}", iso, user_data, meta_data], timeout: 2.minutes)
      File.chmod(iso, 0o644)
      iso
    end

    private def wait_for_agent(name : String, virt_type : String, reporter : Jobs::Reporter) : Nil
      timeout = agent_wait_override || self.class.agent_timeout(virt_type)
      started = Time.instant
      last_log = started
      restarts = 0
      loop do
        reporter.check_cancelled!
        raise Error.new("shutting down") if Runtime.stopping?
        return if agent.ping(name)
        now = Time.instant
        elapsed = now - started
        if elapsed >= timeout
          log_console_tail(name, reporter)
          raise AgentUnavailable.new("the guest agent on #{name} didn't answer within #{timeout.total_seconds.to_i} seconds")
        end
        if !domain_up?(name) && restarts < MAX_DOMAIN_RESTARTS
          restarts += 1
          reporter.log("#{name} is off, starting it again (#{restarts} of #{MAX_DOMAIN_RESTARTS})")
          Virsh.run(["start", name])
        end
        if now - last_log >= progress_interval
          last_log = now
          reporter.log("still waiting for the guest agent, #{elapsed.total_seconds.to_i}s of #{timeout.total_seconds.to_i}s")
        end
        sleep poll_interval
      end
    end

    @osinfo_ids : Set(String)? = nil
    @image_locks = {} of String => Mutex
    @image_locks_mutex = Mutex.new

    def ensure_image(image : HostTypes::ImageSpec, reporter : Jobs::Reporter) : Nil
      return if File.exists?(image.path) || image.source_url.empty? || (image.checksum_url.empty? && image.checksum.empty?)
      with_image_lock(image.path) do
        next if File.exists?(image.path)
        reporter.phase("downloading #{image.name}, the first VM to use it on this host has to wait for this")
        download_image(image, reporter)
      end
    end

    def known_osinfo : Set(String)
      @osinfo_ids ||= begin
        result = Shell.run("virt-install", ["--osinfo", "list"], timeout: Virsh::QUICK)
        result.success? ? Parsers::OsinfoList.parse(result.stdout) : Set(String).new
      rescue Shell::Error
        Set(String).new
      end
    end

    def with_known_osinfo(spec : HostTypes::ProvisionSpec, reporter : Jobs::Reporter) : HostTypes::ProvisionSpec
      image = spec.image
      fallback = image.osinfo_fallback
      return spec if fallback.empty?
      known = known_osinfo
      return spec if known.empty? || known.includes?(image.osinfo)
      reporter.log("this host's libvirt doesn't know #{image.osinfo} yet, using #{fallback} instead")
      spec.copy_with(image: image.copy_with(osinfo: fallback))
    end

    private def wait_for_exec(name : String, reporter : Jobs::Reporter) : Nil
      deadline = Time.instant + cloud_init_timeout
      last_error = ""
      loop do
        reporter.check_cancelled!
        raise Error.new("shutting down") if Runtime.stopping?
        begin
          return if agent.exec(name, ["test", "-e", CloudInit::GUEST_AGENT_READY], timeout: 30.seconds).success?
        rescue error : Host::Error
          last_error = error.message.to_s
        end
        if Time.instant >= deadline
          raise Error.new("the guest agent on #{name} answers but won't run commands yet: #{last_error.presence || "no reason given"}")
        end
        sleep poll_interval
      end
    end

    private def log_console_tail(name : String, reporter : Jobs::Reporter) : Nil
      text = console_log(name, 16384)
      lines = text.gsub(/\e\[[0-9;?]*[A-Za-z]/, "").lines.map(&.strip).reject(&.empty?).last(30)
      return if lines.empty?
      reporter.log("the last lines from #{name}'s console, which usually say what went wrong:")
      lines.each { |line| reporter.log("  #{line[0, 300]}") }
      if lines.any? { |line| line.includes?("Temporary failure resolving") || line.includes?("Ign:") || line.includes?("Could not connect") || line.includes?("Network is unreachable") }
        reporter.log("it looks like #{name} can't reach the internet. check the gateway on the host's Network tab, and ask your provider whether those IPs are live on this host's port and whether they allow extra MAC addresses")
      end
    rescue error
      reporter.log("couldn't read #{name}'s console: #{error.message}")
    end

    private def wait_for_cloud_init(name : String, reporter : Jobs::Reporter) : Nil
      result = guest_run(name, ["cloud-init", "status", "--wait"], cloud_init_timeout, reporter)
      raise Error.new("cloud-init, the first-boot setup inside the VM, didn't finish in #{cloud_init_timeout.total_minutes.to_i} minutes") if timed_out?(result)
      log_output(reporter, result)
      case result.exit_code
      when 0 then reporter.log("cloud-init finished")
      when 2 then reporter.log("cloud-init finished with recoverable errors")
      else        raise Error.new("cloud-init failed with exit code #{result.exit_code}")
      end
    end

    private def detach_seed(name : String, seed_dir : String, reporter : Jobs::Reporter) : Nil
      rows = Parsers::Domblklist.parse(Virsh.run(["domblklist", name, "--details"], timeout: Virsh::QUICK).stdout)
      target = Parsers::Domblklist.cdrom_target(rows)
      if target
        result = Virsh.run(["change-media", name, target, "--eject", "--config", "--live", "--force"])
        unless result.success?
          reporter.log("couldn't eject the seed disk, leaving it attached: #{result.stderr.strip}")
          return
        end
      end
      FileUtils.rm_rf(seed_dir)
      reporter.log("seed disk detached")
    end

    private def run_post_boot(spec : HostTypes::ProvisionSpec, reporter : Jobs::Reporter) : Nil
      name = spec.name
      files = [] of String
      begin
        spec.startup_scripts.each_with_index do |script, index|
          reporter.check_cancelled!
          path = "/root/hotdish-startup-#{index + 1}.sh"
          reporter.phase("running startup script #{index + 1} (#{script.name})")
          Log.debug { "startup script #{index + 1} for #{name}: #{script.body}" }
          agent.write_file(name, path, script.body, 0o700)
          files << path
          run_step(name, ["/bin/bash", path], reporter, "startup script #{script.name}", script_timeout)
        end
        key = spec.tailscale_auth_key.presence
        if key
          reporter.check_cancelled!
          reporter.phase("installing tailscale")
          files << "/root/ts.sh"
          run_step(name, ["curl", "-fsSL", "https://tailscale.com/install.sh", "-o", "/root/ts.sh"], reporter, "tailscale download", 5.minutes)
          run_step(name, ["sh", "/root/ts.sh"], reporter, "tailscale install", 15.minutes)
          reporter.phase("joining your tailnet")
          files << TAILSCALE_KEY_PATH
          agent.write_file(name, TAILSCALE_KEY_PATH, key, 0o600)
          run_step(name, ["tailscale", "up", "--auth-key=file:#{TAILSCALE_KEY_PATH}", "--hostname=#{name}"], reporter, "tailscale up", 5.minutes, [key])
        else
          reporter.log("no Tailscale key set, skipping Tailscale")
        end
      ensure
        remove_guest_files(name, files, reporter)
      end
    end

    private def run_step(name : String, argv : Array(String), reporter : Jobs::Reporter, label : String, timeout : Time::Span, redact : Array(String) = [] of String) : Nil
      result = guest_run(name, argv, timeout, reporter, redact)
      log_output(reporter, result)
      raise Error.new("#{label} timed out after #{timeout.total_minutes.to_i} minutes") if timed_out?(result)
      raise Error.new("#{label} failed with exit code #{result.exit_code}") unless result.success?
    end

    private def guest_run(name : String, argv : Array(String), timeout : Time::Span, reporter : Jobs::Reporter?, redact : Array(String) = [] of String) : HostTypes::ExecResult
      wrapped = ["timeout", "--kill-after=10", timeout.total_seconds.to_i.to_s] + argv
      agent.exec(name, wrapped, timeout: timeout + GUEST_GRACE, redact: redact, reporter: reporter)
    end

    private def timed_out?(result : HostTypes::ExecResult) : Bool
      result.timed_out || result.exit_code == 124 || result.exit_code == 137
    end

    private def grow_guest_filesystem(name : String) : Nil
      @growth_mutex.synchronize { @pending_growth.delete(name) }
      {"growpart", "resizefs"}.each do |module_name|
        result = guest_run(name, ["cloud-init", "single", "--name", module_name], 2.minutes, nil)
        if result.success?
          Log.info { "cloud-init #{module_name} finished on #{name}" }
        else
          Log.warn { "cloud-init #{module_name} on #{name} exited #{result.exit_code}: #{result.stderr.strip}" }
        end
      end
    rescue error : Error
      Log.warn { "couldn't grow the filesystem inside #{name}: #{error.message}" }
    end

    private def mark_growth_pending(name : String) : Nil
      @growth_mutex.synchronize { @pending_growth << name }
    end

    private def disk_sources(name : String) : Array(String)
      result = Virsh.run(["domblklist", name, "--details"], timeout: Virsh::QUICK)
      return [] of String unless result.success?
      Parsers::Domblklist.parse(result.stdout).select { |row| row.device == "disk" }.compact_map(&.source)
    end

    private def check_kept_data_disks!(spec : HostTypes::ProvisionSpec) : Nil
      targets = Set(String).new
      spec.data_disks.each do |disk|
        raise Error.new(DataDiskNames::RULES) unless DataDiskNames.valid?(disk.name)
        target = disk.target || raise Error.new("the extra disk #{disk.name} has no device name to attach it at")
        raise Error.new("#{target} isn't a device name Hot Dish can attach an extra disk at") unless DATA_DISK_TARGETS.includes?(target)
        raise Error.new("two extra disks both want #{target}") unless targets.add?(target)
        path = Paths.data_disk(spec.name, disk.name)
        raise Error.new("the extra disk #{disk.name} isn't on the host at #{path}") unless File.exists?(path)
      end
    end

    private def data_disk_files(name : String) : Array(String)
      return [] of String unless CloudInit::NAME_PATTERN.matches?(name) && Dir.exists?(Paths.disks)
      Dir.children(Paths.disks).compact_map do |file|
        path = File.join(Paths.disks, file)
        path if data_disk_file?(name, path)
      end.sort
    end

    private def data_disk_file?(name : String, path : String) : Bool
      return false unless File.dirname(File.expand_path(path)) == File.expand_path(Paths.disks)
      base = File.basename(path)
      prefix = "#{name}_"
      return false unless base.starts_with?(prefix) && base.ends_with?(".qcow2")
      DataDiskNames.valid?(base[prefix.size...-6])
    end

    private def inside_disks?(path : String) : Bool
      root = File.expand_path(Paths.disks)
      File.expand_path(path).starts_with?("#{root}/")
    end

    private def console_chunk(name : String, offset : Int64, max : Int32) : {Bytes, Int64}?
      raise Error.new("#{name} isn't a valid VM name") unless CloudInit::NAME_PATTERN.matches?(name)
      command, args = privileged(["console-read", name, offset.to_s, max.to_s])
      result = Shell.run(command, args, timeout: Virsh::QUICK)
      unless result.success?
        detail = result.stderr.strip
        return if detail.downcase.includes?("no such file") || detail.downcase.includes?("not found")
        raise Error.new("reading the console of #{name} failed: #{detail.presence || "exit #{result.exit_code}"}")
      end
      size = result.stderr.strip.lines.last?.try(&.strip.to_i64?) || raise Error.new("reading the console of #{name} didn't report a size")
      {result.stdout.to_slice.dup, size}
    end

    private def remove_guest_files(name : String, files : Array(String), reporter : Jobs::Reporter) : Nil
      return if files.empty?
      agent.exec(name, ["rm", "-f"] + files, timeout: 30.seconds)
    rescue error : Error
      reporter.log("couldn't remove #{files.join(" ")} from #{name}: #{error.message}")
    end

    private def log_output(reporter : Jobs::Reporter, result : HostTypes::ExecResult) : Nil
      {result.stdout, result.stderr}.each do |stream|
        stream.each_line { |line| reporter.log(line.rstrip) unless line.strip.empty? }
      end
    end

    private def domain_up?(name : String) : Bool
      result = Virsh.run(["domstate", name], timeout: Virsh::QUICK)
      return false unless result.success?
      state = HostTypes::DomainState.from_virsh(result.stdout)
      state.up? || state.paused?
    end

    private def ignoring_not_running(result : Shell::Result) : Nil
      return if result.success? || result.stderr.includes?("not running") || result.stderr.includes?("not valid")
      raise Virsh.failure(result)
    end

    private def ignoring_missing(result : Shell::Result) : Nil
      return if result.success? || result.stderr.includes?("not running") || Virsh.not_found?(result.stderr)
      raise Virsh.failure(result)
    end

    private def libvirtd_up? : Bool
      return true if Shell.run("systemctl", ["is-active", "libvirtd"], timeout: Virsh::QUICK).stdout.strip == "active"
      online?
    end

    private def virtual_size(path : String, force : Bool = false) : Int64
      args = ["info", "--output=json"]
      args << "--force-share" if force
      args << path
      Parsers::QemuImg.virtual_size(Shell.run!("qemu-img", args, timeout: Virsh::QUICK).stdout)
    end

    private def vm_files(name : String) : Array(String)
      (Dir.glob(File.join(Paths.disks, "#{name}.qcow2*")) + Dir.glob(File.join(Paths.disks, "#{name}_*.qcow2*"))).uniq.sort!
    end

    private def allocated_virtual_bytes(name : String) : Int64
      paths = [Paths.disk(name)] + Dir.glob(File.join(Paths.disks, "#{name}_*.qcow2"))
      paths.sum(0_i64) { |path| path_virtual_bytes(path) }
    end

    private def path_virtual_bytes(path : String) : Int64
      modified = File.info?(path).try(&.modification_time)
      return 0_i64 unless modified
      cached = @disk_mutex.synchronize { @disk_sizes[path]? }
      return cached[1] if cached && cached[0] == modified
      size = virtual_size(path, force: true)
      @disk_mutex.synchronize { @disk_sizes[path] = {modified, size} }
      size
    rescue Error | Shell::Error
      0_i64
    end

    private def disk_sizes(path : String) : {Int64, Int64}
      probe = path
      while !File.exists?(probe) && probe != "/"
        probe = File.dirname(probe)
      end
      Parsers::Df.sizes(Shell.run("df", ["-B1", "--output=size,avail", probe], env: {"LC_ALL" => "C"}, timeout: Virsh::QUICK).stdout) || {0_i64, 0_i64}
    end

    private def cpu_count : Int32
      Shell.run("nproc", timeout: Virsh::QUICK).stdout.strip.to_i? || System.cpu_count.to_i
    end

    private def privileged(subcommand : Array(String)) : {String, Array(String)}
      full = sudo + [Paths.helper] + subcommand
      {full.first, full[1..]}
    end

    private def helper(subcommand : String) : Shell::Result
      command, args = privileged([subcommand])
      Shell.run!(command, args, timeout: HELPER_TIMEOUT)
    end

    private def complete_utf8_length(bytes : Bytes) : Int32
      size = bytes.size
      return size if size == 0 || bytes[size - 1] < 0x80
      index = size - 1
      back = 0
      while index >= 0 && back < 3 && (bytes[index] & 0xC0) == 0x80
        index -= 1
        back += 1
      end
      return size if index < 0
      lead = bytes[index]
      needed = if lead >= 0xF0
                 4
               elsif lead >= 0xE0
                 3
               elsif lead >= 0xC0
                 2
               else
                 1
               end
      size - index >= needed ? size : index
    end
  end
end
