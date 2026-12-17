require "./state"
require "./telemetry"
require "./guest_shell"
require "./backup_pipeline"
require "digest/sha256"
require "json"
require "uuid"
require "../host"
require "../local_host/local_host"
require "./fake_domain"
require "./fake_serial"
require "./fake_snapshots"
require "./fake_move"
require "../backups/manifest"
require "../s3/upload"
require "./fake_tuning"
require "./fake_rescue"
require "./fake_disks"
require "./fake_images"
require "./fake_import"
require "./fake_panel"
require "../rescue_state"

module Hotdish
  class FakeHost < Host
    Log = ::Log.for("fake_host")

    property sleep_scale : Float64
    getter files_written = [] of {String, String}

    def initialize(id : Int64, name : String, @sleep_scale : Float64 = 1.0, seed : Int32 = 1)
      super(id, name)
      @fake = State.new(name, seed)
      @telemetry = Telemetry.new(@fake)
      @guest_shell = GuestShell.new(@fake)
      @private_networks = Set(String).new
      @vlan_bridges = {} of Int32 => String
      @bridges = {} of String => String
      @pending = HostTypes::PendingUpdates.new(7, 2, false, ["libc6", "libssl3t64", "openssh-server", "tzdata", "systemd", "curl", "linux-image-generic"])
      @online = true
      seed_domains
    end

    property? online : Bool

    def online? : Bool
      @online
    end

    def list_domains : Array(HostTypes::DomainInfo)
      @fake.mutex.synchronize { @fake.domains.values.map(&.to_info) }
    end

    def domain(name : String) : HostTypes::DomainInfo?
      @fake.mutex.synchronize { @fake.domains[name]?.try(&.to_info) }
    end

    def adopt_info(name : String) : HostTypes::DomainInfo
      domain(name) || raise NotFound.new("no VM named #{name} on #{@name}")
    end

    def provision(spec : HostTypes::ProvisionSpec, reporter : Jobs::Reporter) : String
      name = spec.name
      LocalHost::CloudInit.render(spec)
      raise Error.new("#{@name} already has a VM named #{name}") if @fake.mutex.synchronize { @fake.domains.has_key?(name) }

      remember_image(spec.image) unless spec.image.path.empty? || list_images.any? { |file| file.file == File.basename(spec.image.path) }
      reporter.phase("preparing disk")
      reporter.log("converting #{File.basename(spec.image.path)} to a qcow2 disk")
      nap(1.2)
      reporter.log("resizing the disk to #{spec.disk_gb}G")
      nap(0.3)
      reporter.check_cancelled!

      reporter.phase("writing the cloud-init settings")
      nap(0.3)
      reporter.check_cancelled!

      reporter.phase("creating the VM on #{spec.virt_type == "kvm" ? "kvm" : "qemu"}")
      domain = FakeDomain.new(name, new_uuid, HostTypes::DomainState::Running, spec.vcpus, spec.ram_mb, spec.disk_gb, spec.network.mac.downcase, spec.network.address)
      domain.cpu_mode = spec.cpu_mode
      domain.watchdog = spec.watchdog
      domain.return_memory = spec.return_memory
      spec.numa.try do |pin|
        pin.node.try { |id| raise Error.new("#{@name} has no NUMA node #{id}") if numa_nodes.none?(&.id.==(id)) }
        domain.numa = pin.anywhere? ? nil : pin
      end
      domain.running_setup = domain.saved_setup(spec.data_disks.compact_map(&.target), numa_nodes)
      spec.limits.try { |limits| domain.limits = limits }
      domain.console << boot_banner(name)
      spec.password_hash.presence.try { |hash| domain.passwords[spec.username] = hash }
      domain.ssh_password = spec.ssh_password
      @fake.mutex.synchronize do
        kept = @fake.data_disks[name]? || {} of String => FakeDataDisk
        spec.data_disks.each do |disk|
          raise Error.new("#{name} has no extra disk called #{disk.name} to attach") unless kept.has_key?(disk.name)
        end
        @fake.data_disks[name] = spec.data_disks.to_h { |disk| {disk.name, FakeDataDisk.new(disk.target || kept[disk.name].target, disk.size_gb, true)} }
        @fake.domains[name] = domain
        @bridges[name] = spec.network.bridge
      end
      nap(0.8)
      reporter.check_cancelled!

      if rules = spec.firewall_rules
        reporter.phase("applying the firewall")
        set_firewall(name, spec.network.mac, spec.network.addresses, rules)
      else
        reporter.phase("locking the VM to its address")
        set_ip_filter(name, spec.network.mac, spec.network.addresses)
      end
      nap(0.2)
      reporter.check_cancelled!

      reporter.phase("waiting for guest agent")
      2.times do |index|
        nap(1.0)
        reporter.log("still waiting for the guest agent, #{(index + 1) * 15}s of 1200s")
      end
      reporter.log("guest agent answered")
      reporter.check_cancelled!

      reporter.phase("waiting for cloud-init")
      nap(1.5)
      domain.console << "[   14.220931] cloud-init[702]: Cloud-init v. 24.1.3 finished\r\n"
      reporter.log("cloud-init finished")
      reporter.log("seed disk detached")
      reporter.check_cancelled!

      spec.startup_scripts.each_with_index do |script, index|
        reporter.phase("running startup script #{index + 1} (#{script.name})")
        nap(0.8)
        domain.files["/root/hotdish-startup-#{index + 1}.sh"] = {script.body, 0o700}
        reporter.log("startup script #{script.name} finished")
        domain.files.delete("/root/hotdish-startup-#{index + 1}.sh")
        reporter.check_cancelled!
      end

      if spec.tailscale_auth_key.presence
        reporter.phase("installing tailscale")
        nap(1.0)
        reporter.phase("joining your tailnet")
        nap(0.5)
        domain.tailscale_ip = "100.101.#{@fake.random.rand(1..250)}.#{@fake.random.rand(1..250)}"
        reporter.log("tailscale is up as #{name}")
      else
        reporter.log("no tailscale key configured, skipping tailscale")
      end
      domain.uuid
    end

    def power(name : String, action : HostTypes::PowerAction) : Nil
      domain = fetch(name)
      case action
      in .start?
        domain.setup_pending = false unless domain.up?
        domain.running_setup = fake_saved_setup(name, domain) unless domain.up?
        domain.state = HostTypes::DomainState::Running
        domain.console << boot_banner(name)
      in .shutdown?, .force_off?
        domain.state = HostTypes::DomainState::ShutOff
        domain.running_setup = nil
        domain.console << "[  310.118201] systemd[1]: Reached target poweroff.target\r\n"
      in .reboot?
        raise Error.new("#{name} isn't running") unless domain.up?
        domain.console << "[  311.002114] systemd[1]: Rebooting.\r\n" << boot_banner(name)
      end
    end

    def set_resources(name : String, vcpus : Int32?, ram_mb : Int64?) : Nil
      domain = fetch(name)
      raise Error.new("a VM needs at least 1 vCPU") if vcpus && vcpus < 1
      domain.vcpus = vcpus if vcpus
      domain.ram_mb = ram_mb if ram_mb
    end

    def grow_disk(name : String, disk_gb : Int64) : Nil
      domain = fetch(name)
      raise Error.new("#{name} has snapshots, so delete them before growing its disk") unless domain.snapshots.empty?
      raise Error.new("disks can only grow, #{name} is #{domain.disk_gb} GB and you asked for #{disk_gb} GB") if disk_gb < domain.disk_gb
      forget_checkpoint(name) unless disk_gb == domain.disk_gb
      domain.disk_gb = disk_gb
    end

    def remove_domain(name : String) : Nil
      @fake.mutex.synchronize do
        @fake.domains.delete(name)
        @fake.data_disks.delete(name)
      end
      forget_checkpoint(name)
    end

    def remove_domain_keeping_data_disks(name : String) : Nil
      @fake.mutex.synchronize do
        @fake.domains.delete(name)
        @fake.data_disks[name]?.try { |disks| disks.each { |key, disk| disks[key] = disk.copy_with(live: false) } }
      end
      forget_checkpoint(name)
    end

    def backup_chains? : Bool
      true
    end

    def checkpoint(name : String) : String?
      @fake.mutex.synchronize { @fake.checkpoints[name]?.try(&.checkpoint) }
    end

    def forget_checkpoint(name : String) : Nil
      @fake.mutex.synchronize { @fake.checkpoints.delete(name) }
    end

    def set_ip_filter(name : String, mac : String, addresses : Array(String)) : Nil
      domain = fetch(name)
      raise Error.new("#{name} has no network interface with MAC #{mac}") unless domain.mac == mac.downcase
      raise Error.new("a traffic filter needs at least one IP address") if addresses.empty?
      domain.filter_addresses = addresses.dup
    end

    def set_firewall(name : String, mac : String, addresses : Array(String), rules : Array(HostTypes::FirewallRule)?) : Nil
      domain = fetch(name)
      if domain.filter_addresses.empty?
        set_ip_filter(name, mac, addresses)
      else
        raise Error.new("#{name} has no network interface with MAC #{mac}") unless domain.mac == mac.downcase
      end
      @fake.mutex.synchronize { domain.firewall_rules = rules.try(&.uniq) }
    end

    def firewall_rules(name : String) : Array(HostTypes::FirewallRule)?
      @fake.mutex.synchronize { @fake.domains[name]?.try(&.firewall_rules.dup) }
    end

    def ensure_private_network(key : String) : Nil
      raise Error.new("#{key} isn't a valid private network key") unless key.matches?(/\Ahd-priv-\d+\z/)
      @fake.mutex.synchronize { @private_networks << key }
    end

    def remove_private_network(key : String) : Nil
      raise Error.new("#{key} isn't a valid private network key") unless key.matches?(/\Ahd-priv-\d+\z/)
      @fake.mutex.synchronize do
        @private_networks.delete(key)
        @fake.domains.each_value { |domain| domain.private_nics.reject! { |_, network| network == key } }
      end
    end

    def attach_private_nic(name : String, key : String, mac : String) : Nil
      domain = fetch(name)
      @fake.mutex.synchronize do
        raise Error.new("no private network #{key}") unless @private_networks.includes?(key)
        domain.private_nics[mac.downcase] = key
      end
    end

    def detach_private_nic(name : String, mac : String) : Nil
      domain = fetch(name)
      @fake.mutex.synchronize { domain.private_nics.delete(mac.downcase) }
    end

    def ensure_vlan_bridge(bridge : String, vlan : Int32) : String
      raise Error.new("VLAN #{vlan} is out of range, use 1 to 4094") unless 1 <= vlan <= 4094
      @fake.mutex.synchronize { @vlan_bridges[vlan] = "hdbr#{vlan}" }
    end

    def remove_vlan_bridge(vlan : Int32) : Nil
      raise Error.new("VLAN #{vlan} is out of range, use 1 to 4094") unless 1 <= vlan <= 4094
      @fake.mutex.synchronize { @vlan_bridges.delete(vlan) }
    end

    property ipv6_supported : Bool = true
    getter routed_ipv6 = [] of {String, String}

    def ipv6? : Bool
      ipv6_supported
    end

    def prepare_ipv6(bridge : String, routed : Array(String)) : Nil
      raise Error.new(ipv6_update_message) unless ipv6_supported
      @fake.mutex.synchronize { routed.each { |address| @routed_ipv6 << {bridge, address} unless @routed_ipv6.includes?({bridge, address}) } }
    end

    def vlan_bridges : Hash(Int32, String)
      @fake.mutex.synchronize { @vlan_bridges.dup }
    end

    def bridge_of(name : String) : String?
      @fake.mutex.synchronize { @bridges[name]? }
    end

    def private_networks : Array(String)
      @fake.mutex.synchronize { @private_networks.to_a }
    end

    def private_nics(name : String) : Hash(String, String)
      @fake.mutex.synchronize { @fake.domains[name]?.try(&.private_nics.dup) || {} of String => String }
    end

    def filter_addresses(name : String) : Array(String)
      @fake.mutex.synchronize { @fake.domains[name]?.try(&.filter_addresses.dup) || [] of String }
    end

    def agent_ping(name : String) : Bool
      @fake.mutex.synchronize { @fake.domains[name]?.try(&.up?) || false }
    end

    def exec(name : String, argv : Array(String), input : String? = nil, timeout : Time::Span = 60.seconds) : HostTypes::ExecResult
      raise Error.new("exec needs a command to run") if argv.empty?
      require_agent(name)
      canned(name, command_line(argv), input)
    end

    def write_file(name : String, path : String, content : String, mode : Int32 = 0o644) : Nil
      domain = require_agent(name)
      domain.files[path] = {content, mode}
      @files_written << {name, path}
    end

    def sets_vm_passwords? : Bool
      true
    end

    def set_user_password(name : String, user : String, password_hash : String?) : Nil
      domain = require_agent(name)
      @fake.mutex.synchronize { domain.passwords[user] = password_hash || "!" }
    end

    def password_of(name : String, user : String) : String?
      @fake.mutex.synchronize { @fake.domains[name]?.try(&.passwords[user]?) }
    end

    def ssh_password?(name : String) : Bool
      @fake.mutex.synchronize { @fake.domains[name]?.try(&.ssh_password) || false }
    end

    def file(name : String, path : String) : {String, Int32}?
      @fake.mutex.synchronize { @fake.domains[name]?.try(&.files[path]?) }
    end

    def filter_address(name : String) : String?
      @fake.mutex.synchronize { @fake.domains[name]?.try(&.filter_address) }
    end

    def guest_filesystems(name : String) : Array(HostTypes::GuestFilesystem)?
      domain = require_agent(name)
      total = domain.disk_gb * 1024 * 1024 * 1024
      boot = 1024_i64 * 1024 * 1024
      root = total - boot
      [
        HostTypes::GuestFilesystem.new("/", "ext4", root, (root * domain.fill).to_i64),
        HostTypes::GuestFilesystem.new("/boot", "ext4", boot, boot // 9),
      ]
    end

    def vm_disk_usage : Array(HostTypes::VmDiskUsage)
      @fake.mutex.synchronize do
        @fake.domains.values.map do |domain|
          data = @fake.data_disks[domain.name]?.try(&.values.sum(0_i64, &.size_gb)) || 0_i64
          HostTypes::VmDiskUsage.new(domain.name, ((domain.disk_gb * domain.fill + data * 0.1) * 1024 * 1024 * 1024).to_i64 + 512_i64 * 1024 * 1024)
        end
      end
    end

    def guest_interfaces(name : String) : Array(HostTypes::GuestInterface)
      domain = require_agent(name)
      interfaces = [
        HostTypes::GuestInterface.new("lo", "00:00:00:00:00:00", ["127.0.0.1", "::1"]),
        HostTypes::GuestInterface.new("eth0", domain.mac, ([domain.address] + domain.filter_addresses).uniq + ["fe80::5054:ff:fe#{domain.mac.split(":")[3..].join(":").delete(':')[0, 2]}:#{domain.mac.split(":")[4..].join}"]),
      ]
      if tailscale = domain.tailscale_ip
        interfaces << HostTypes::GuestInterface.new("tailscale0", nil, [tailscale])
      end
      interfaces
    end

    def host_stats : HostTypes::HostStats
      @telemetry.host_stats
    end

    def domain_stats : Array(HostTypes::DomainStats)
      with_crashes(@telemetry.domain_stats)
    end

    def hardware : HostTypes::Hardware?
      @telemetry.hardware
    end

    def capacity : HostTypes::Capacity
      @telemetry.capacity
    end

    def backup(request : HostTypes::BackupRequest, reporter : Jobs::Reporter) : HostTypes::BackupResult
      BackupPipeline.new(@fake, self).backup(request, reporter)
    end

    def restore(request : HostTypes::RestoreRequest, reporter : Jobs::Reporter) : Nil
      BackupPipeline.new(@fake, self).restore(request, reporter)
    end

    def cancel_domain_job(name : String) : Nil
      fetch(name)
    end

    def refresh_image(image : HostTypes::ImageSpec, source_url : String, checksum_url : String, reporter : Jobs::Reporter) : String
      reporter.phase("fetching checksums")
      nap(0.2)
      reporter.phase("downloading #{File.basename(source_url)}")
      total = 620_000_000_i64
      4.times do |index|
        nap(0.25)
        reporter.progress("downloading", bytes_done: total * (index + 1) // 4, bytes_total: total, rate: 50_000_000_i64)
        reporter.check_cancelled!
      end
      reporter.phase("swapping in #{File.basename(source_url)}")
      Digest::SHA256.hexdigest("#{source_url}:#{checksum_url}")
    end

    def console_log(name : String, bytes : Int32 = 65536) : String
      domain = @fake.mutex.synchronize { @fake.domains[name]? } || return ""
      text = domain.console.to_s
      text.bytesize > bytes ? text.byte_slice(text.bytesize - bytes).scrub : text
    end

    def console_read(name : String, offset : Int64) : {String, Int64}
      domain = @fake.mutex.synchronize { @fake.domains[name]? } || return {"", 0_i64}
      if domain.up?
        domain.console << "[#{"%10.6f" % (Time.instant - @fake.booted_at).total_seconds}] fake: heartbeat from #{name} at #{Time.utc.to_s("%H:%M:%S")}\r\n"
      end
      text = domain.console.to_s
      size = text.bytesize.to_i64
      if offset < 0
        start = Math.max(0_i64, size + offset)
        return {text.byte_slice(start.to_i, (size - start).to_i).scrub, size}
      end
      offset = 0_i64 if offset > size
      {text.byte_slice(offset.to_i, (size - offset).to_i).scrub, size}
    end

    def open_serial(name : String) : IO
      raise Error.new("#{name} isn't running") unless fetch(name).up?
      FakeSerial.open(self, name)
    end

    def open_vnc(name : String) : IO
      raise Error.new("the fake host has no VNC console")
    end

    def pending_updates : HostTypes::PendingUpdates
      @pending
    end

    def apt_upgrade(reporter : Jobs::Reporter) : Nil
      reporter.phase("running apt upgrade")
      reporter.log("Reading package lists...")
      nap(0.4)
      @pending.packages.each do |package|
        reporter.log("Unpacking #{package} ...")
        nap(0.15)
        reporter.check_cancelled!
      end
      reporter.log("Processing triggers for man-db ...")
      nap(0.2)
      @pending = HostTypes::PendingUpdates.new(0, 0, true, [] of String)
    end

    def reboot_host : Nil
      @fake.booted_at = Time.instant
      @pending = HostTypes::PendingUpdates.new(@pending.count, @pending.security_count, false, @pending.packages)
    end

    def smart : Array(HostTypes::SmartReport)
      [
        HostTypes::SmartReport.new("/dev/nvme0", true, "PASSED"),
        HostTypes::SmartReport.new("/dev/sda", true, "PASSED"),
        HostTypes::SmartReport.new("/dev/sdb", true, "PASSED"),
      ]
    end

    @tailscale_ssh = "off"
    property vm_firewall_state : String = "off"
    @hardened = false

    def harden(action : String) : String
      raise Host::Error.new("unknown hardening step #{action}") unless action.in?("apply", "confirm", "undo")
      @hardened = action != "undo"
      "#{action} done"
    end

    getter applied_choices : HostHardening::Choices? = nil

    def harden_apply(choices : HostHardening::Choices) : String
      choices.validate!
      @applied_choices = choices
      harden("apply")
    rescue error : HostHardening::ChoiceError
      raise Host::Error.new(error.message || "those hardening choices don't work together")
    end

    def hardening(choices : HostHardening::Choices) : Array(HostTypes::HardeningCheck)
      hardening.map do |check|
        if choices.turned_off?(check.key)
          HostTypes::HardeningCheck.new(check.key, check.label, true, "turned off in your hardening choices, so hotdish leaves it alone", "off")
        else
          check
        end
      end
    end

    def hardening_choices? : Bool
      true
    end

    def tailscale_ssh : String
      @tailscale_ssh
    end

    def set_tailscale_ssh(on : Bool) : String
      @tailscale_ssh = on ? "on" : "off"
    end

    def vm_firewalls : String
      @vm_firewall_state
    end

    def set_vm_firewalls(on : Bool) : String
      raise Error.new("VM firewalls can't be turned on here because #{@vm_firewall_state.lchop("blocked:")}") if on && @vm_firewall_state.starts_with?("blocked:")
      @vm_firewall_state = on ? "on" : "off"
    end

    def hardening : Array(HostTypes::HardeningCheck)
      done = @hardened
      [
        HostTypes::HardeningCheck.new("ssh_key_only", "SSH is key-only", done, done ? "password and keyboard-interactive logins are off, root needs a key" : "still allowed through: PasswordAuthentication", "harden"),
        HostTypes::HardeningCheck.new("ssh_tailscale_only", "SSH listens only on Tailscale", done, done ? "listening on 100.64.0.10" : "listening on 0.0.0.0 ::", "harden"),
        HostTypes::HardeningCheck.new("firewall", "Firewall is active", done, done ? "nftables table inet hotdish is loaded, default drop" : "the hotdish nftables table (default drop) isn't loaded", "harden"),
        HostTypes::HardeningCheck.new("bridge_nf", "VM firewalls can work", true, "bridge filtering is on for iptables (VM firewalls), off for ip6tables and arptables", "harden"),
        HostTypes::HardeningCheck.new("apparmor", "AppArmor is enforcing", true, "apparmor is loaded and no libvirt profile is disabled", "manual"),
        HostTypes::HardeningCheck.new("sysctl", "Kernel sysctls are hardened", done, done ? "all values match" : "differs: kernel.kptr_restrict=1", "harden"),
        HostTypes::HardeningCheck.new("unattended_upgrades", "Unattended security upgrades are on", true, "installed, runs daily, never reboots on its own", "harden"),
        HostTypes::HardeningCheck.new("storage", "VM storage is off the root filesystem", false, "/var/lib/hotdish/host is on the same disk as the system (/)", "info"),
        HostTypes::HardeningCheck.new("accounts", "Accounts with a password", true, "accounts with a password: ubuntu", "info"),
      ]
    end

    def journal(lines : Int32 = 500) : String
      count = lines.clamp(1, 200)
      now = Time.utc
      String.build do |io|
        count.times do |index|
          stamp = (now - (count - index).seconds).to_s("%Y-%m-%dT%H:%M:%S+0000")
          io << stamp << " fake-host hotdish[1234]: " << journal_message(index) << "\n"
        end
      end
    end

    def canned(name : String, command : String, input : String? = nil) : HostTypes::ExecResult
      @guest_shell.canned(name, command, input)
    end

    private def command_line(argv : Array(String)) : String
      @guest_shell.command_line(argv)
    end

    private def fetch(name : String) : FakeDomain
      @fake.fetch(name)
    end

    private def require_agent(name : String) : FakeDomain
      @fake.require_agent(name)
    end

    private def nap(seconds : Float64) : Nil
      scaled = seconds * sleep_scale
      if scaled > 0
        sleep scaled.seconds
      else
        Fiber.yield
      end
    end

    private def new_uuid : String
      @fake.new_uuid
    end

    private def random_mac : String
      @fake.random_mac
    end

    private def boot_banner(name : String) : String
      @fake.boot_banner(name)
    end

    private def journal_message(index : Int32) : String
      case index % 6
      when 0 then "listening on 127.0.0.1:8040"
      when 1 then "sampled host stats"
      when 2 then "ran virsh domstats exit_code=0"
      when 3 then "job finished kind=start_vm"
      when 4 then "backup scheduler tick, nothing due"
      else        "sampled 3 domains"
      end
    end

    private def seed_domains : Nil
      [
        {"web01", 2, 2048_i64, 20_i64, "52:54:00:11:00:01", "10.77.0.11", HostTypes::DomainState::Running, 18.0},
        {"db01", 4, 8192_i64, 100_i64, "52:54:00:11:00:02", "10.77.0.12", HostTypes::DomainState::Running, 32.0},
        {"build01", 2, 4096_i64, 40_i64, "52:54:00:11:00:03", "10.77.0.13", HostTypes::DomainState::ShutOff, 5.0},
      ].each do |name, vcpus, ram, disk, mac, address, state, load|
        domain = FakeDomain.new(name, new_uuid, state, vcpus, ram, disk, mac, address, load)
        domain.filter_address = address
        domain.console << boot_banner(name) if state.up?
        domain.tailscale_ip = "100.64.0.#{@fake.domains.size + 10}" if state.up?
        @fake.domains[name] = domain
      end
    end
  end
end
