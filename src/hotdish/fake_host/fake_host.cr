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
      @random = Random.new(seed.to_u64)
      @mutex = Mutex.new
      @domains = {} of String => FakeDomain
      @private_networks = Set(String).new
      @vlan_bridges = {} of Int32 => String
      @bridges = {} of String => String
      @booted_at = Time.instant
      @pending = HostTypes::PendingUpdates.new(7, 2, false, ["libc6", "libssl3t64", "openssh-server", "tzdata", "systemd", "curl", "linux-image-generic"])
      @last_sample_at = Time.instant
      @online = true
      @checkpoints = {} of String => HostTypes::ChainParent
      seed_domains
    end

    property? online : Bool

    def online? : Bool
      @online
    end

    def list_domains : Array(HostTypes::DomainInfo)
      @mutex.synchronize { @domains.values.map(&.to_info) }
    end

    def domain(name : String) : HostTypes::DomainInfo?
      @mutex.synchronize { @domains[name]?.try(&.to_info) }
    end

    def adopt_info(name : String) : HostTypes::DomainInfo
      domain(name) || raise NotFound.new("no VM named #{name} on #{@name}")
    end

    def provision(spec : HostTypes::ProvisionSpec, reporter : Jobs::Reporter) : String
      name = spec.name
      LocalHost::CloudInit.render(spec)
      raise Error.new("#{@name} already has a VM named #{name}") if @mutex.synchronize { @domains.has_key?(name) }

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
      @mutex.synchronize do
        kept = @data_disks[name]? || {} of String => FakeDataDisk
        spec.data_disks.each do |disk|
          raise Error.new("#{name} has no extra disk called #{disk.name} to attach") unless kept.has_key?(disk.name)
        end
        @data_disks[name] = spec.data_disks.to_h { |disk| {disk.name, FakeDataDisk.new(disk.target || kept[disk.name].target, disk.size_gb, true)} }
        @domains[name] = domain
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
        domain.tailscale_ip = "100.101.#{@random.rand(1..250)}.#{@random.rand(1..250)}"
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
      @mutex.synchronize do
        @domains.delete(name)
        @data_disks.delete(name)
      end
      forget_checkpoint(name)
    end

    def remove_domain_keeping_data_disks(name : String) : Nil
      @mutex.synchronize do
        @domains.delete(name)
        @data_disks[name]?.try { |disks| disks.each { |key, disk| disks[key] = disk.copy_with(live: false) } }
      end
      forget_checkpoint(name)
    end

    def backup_chains? : Bool
      true
    end

    def checkpoint(name : String) : String?
      @mutex.synchronize { @checkpoints[name]?.try(&.checkpoint) }
    end

    def forget_checkpoint(name : String) : Nil
      @mutex.synchronize { @checkpoints.delete(name) }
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
      @mutex.synchronize { domain.firewall_rules = rules.try(&.uniq) }
    end

    def firewall_rules(name : String) : Array(HostTypes::FirewallRule)?
      @mutex.synchronize { @domains[name]?.try(&.firewall_rules.dup) }
    end

    def ensure_private_network(key : String) : Nil
      raise Error.new("#{key} isn't a valid private network key") unless key.matches?(/\Ahd-priv-\d+\z/)
      @mutex.synchronize { @private_networks << key }
    end

    def remove_private_network(key : String) : Nil
      raise Error.new("#{key} isn't a valid private network key") unless key.matches?(/\Ahd-priv-\d+\z/)
      @mutex.synchronize do
        @private_networks.delete(key)
        @domains.each_value { |domain| domain.private_nics.reject! { |_, network| network == key } }
      end
    end

    def attach_private_nic(name : String, key : String, mac : String) : Nil
      domain = fetch(name)
      @mutex.synchronize do
        raise Error.new("no private network #{key}") unless @private_networks.includes?(key)
        domain.private_nics[mac.downcase] = key
      end
    end

    def detach_private_nic(name : String, mac : String) : Nil
      domain = fetch(name)
      @mutex.synchronize { domain.private_nics.delete(mac.downcase) }
    end

    def ensure_vlan_bridge(bridge : String, vlan : Int32) : String
      raise Error.new("VLAN #{vlan} is out of range, use 1 to 4094") unless 1 <= vlan <= 4094
      @mutex.synchronize { @vlan_bridges[vlan] = "hdbr#{vlan}" }
    end

    def remove_vlan_bridge(vlan : Int32) : Nil
      raise Error.new("VLAN #{vlan} is out of range, use 1 to 4094") unless 1 <= vlan <= 4094
      @mutex.synchronize { @vlan_bridges.delete(vlan) }
    end

    property ipv6_supported : Bool = true
    getter routed_ipv6 = [] of {String, String}

    def ipv6? : Bool
      ipv6_supported
    end

    def prepare_ipv6(bridge : String, routed : Array(String)) : Nil
      raise Error.new(ipv6_update_message) unless ipv6_supported
      @mutex.synchronize { routed.each { |address| @routed_ipv6 << {bridge, address} unless @routed_ipv6.includes?({bridge, address}) } }
    end

    def vlan_bridges : Hash(Int32, String)
      @mutex.synchronize { @vlan_bridges.dup }
    end

    def bridge_of(name : String) : String?
      @mutex.synchronize { @bridges[name]? }
    end

    def private_networks : Array(String)
      @mutex.synchronize { @private_networks.to_a }
    end

    def private_nics(name : String) : Hash(String, String)
      @mutex.synchronize { @domains[name]?.try(&.private_nics.dup) || {} of String => String }
    end

    def filter_addresses(name : String) : Array(String)
      @mutex.synchronize { @domains[name]?.try(&.filter_addresses.dup) || [] of String }
    end

    def agent_ping(name : String) : Bool
      @mutex.synchronize { @domains[name]?.try(&.up?) || false }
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
      @mutex.synchronize { domain.passwords[user] = password_hash || "!" }
    end

    def password_of(name : String, user : String) : String?
      @mutex.synchronize { @domains[name]?.try(&.passwords[user]?) }
    end

    def ssh_password?(name : String) : Bool
      @mutex.synchronize { @domains[name]?.try(&.ssh_password) || false }
    end

    def file(name : String, path : String) : {String, Int32}?
      @mutex.synchronize { @domains[name]?.try(&.files[path]?) }
    end

    def filter_address(name : String) : String?
      @mutex.synchronize { @domains[name]?.try(&.filter_address) }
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
      @mutex.synchronize do
        @domains.values.map do |domain|
          data = @data_disks[domain.name]?.try(&.values.sum(0_i64, &.size_gb)) || 0_i64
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
      domains = @mutex.synchronize { @domains.values }
      load = domains.select(&.up?).sum(&.base_load) / 32.0
      cpu = (load + wobble(6.0)).clamp(1.0, 99.0).round(1)
      total_kb = 64_i64 * 1024 * 1024
      used_kb = (total_kb * (0.28 + domains.select(&.up?).sum(&.ram_mb) / 65536.0 * 0.5 + wobble(0.01))).to_i64.clamp(0_i64, total_kb)
      load1 = (cpu / 100.0 * 32.0 / 4.0 + wobble(0.2)).clamp(0.01, 64.0).round(2)
      HostTypes::HostStats.new(
        ts: Time.utc.to_unix,
        cpu_percent: cpu,
        cpu_count: 32,
        memory_total_kb: total_kb,
        memory_used_kb: used_kb,
        load1: load1,
        load5: (load1 * 0.9).round(2),
        load15: (load1 * 0.8).round(2),
        uptime_seconds: 86_400_i64 * 12 + (Time.instant - @booted_at).total_seconds.to_i64,
        disks: [
          HostTypes::DiskUsage.new("/", "/dev/nvme0n1p2", 500_000_000_000_i64, 118_000_000_000_i64 + @random.rand(0..500_000_000)),
          HostTypes::DiskUsage.new("/var/lib/hotdish/host", "/dev/vg0/vms", 2_000_000_000_000_i64, 640_000_000_000_i64 + @random.rand(0..2_000_000_000)),
        ],
        disk_read_bps: positive(2_500_000, 2_000_000),
        disk_write_bps: positive(4_000_000, 3_000_000),
        network: [
          HostTypes::NetRate.new("eno1", positive(900_000, 700_000), positive(400_000, 300_000)),
          HostTypes::NetRate.new("br0", positive(850_000, 650_000), positive(380_000, 280_000)),
        ],
        temperatures: [
          HostTypes::Temperature.new("coretemp Package id 0", (52.0 + wobble(4.0)).round(1)),
          HostTypes::Temperature.new("nvme Composite", (41.0 + wobble(2.0)).round(1)),
        ],
        raid: [HostTypes::RaidArray.new("md0", "active", false)],
        libvirtd_up: true
      )
    end

    def domain_stats : Array(HostTypes::DomainStats)
      with_crashes(sampled_domain_stats)
    end

    private def sampled_domain_stats : Array(HostTypes::DomainStats)
      now = Time.utc.to_unix
      domains = @mutex.synchronize { @domains.values }
      domains.map do |domain|
        if domain.up?
          total_kb = domain.ram_mb * 1024
          used_kb = (total_kb * (0.35 + wobble(0.03))).to_i64.clamp(0_i64, total_kb)
          HostTypes::DomainStats.new(
            ts: now,
            name: domain.name,
            state: domain.state,
            cpu_percent: (domain.base_load + wobble(8.0)).clamp(0.5, 99.0).round(1),
            vcpus: domain.vcpus,
            memory_total_kb: total_kb,
            memory_used_kb: used_kb,
            disk_read_bps: positive(300_000, 250_000),
            disk_write_bps: positive(500_000, 400_000),
            net_rx_bps: positive(120_000, 100_000),
            net_tx_bps: positive(60_000, 50_000),
            memory_rss_kb: domain.return_memory ? (used_kb * 1.15).to_i64.clamp(0_i64, total_kb) : (total_kb * 0.9).to_i64
          )
        else
          HostTypes::DomainStats.new(now, domain.name, domain.state, 0.0, domain.vcpus, domain.ram_mb * 1024, nil, 0_i64, 0_i64, 0_i64, 0_i64)
        end
      end
    end

    def hardware : HostTypes::Hardware?
      gib = 1024_i64 * 1024 * 1024
      HostTypes::Hardware.new(
        cpu_model: "AMD EPYC 7443P 24-Core Processor",
        sockets: 1,
        cores: 24,
        threads: 48,
        base_mhz: 2850.0,
        max_mhz: 4035.0,
        virtualization: true,
        sys_vendor: "Supermicro",
        product_name: "AS -1114S-WN10RT",
        board_vendor: "Supermicro",
        board_name: "H12SSW-NTR",
        bios_version: "2.5",
        bios_date: "09/14/2022",
        memory_total_bytes: 64_i64 * gib,
        dimm_count: 4,
        memory_type: "DDR4",
        memory_speed_mts: 3200,
        ecc: true,
        disks: [
          HostTypes::HardwareDisk.new("nvme0n1", "SAMSUNG MZQL21T9HCJR-00A07", 1_920_383_410_176_i64, false, true, "S64GNE0R500123"),
          HostTypes::HardwareDisk.new("nvme1n1", "SAMSUNG MZQL21T9HCJR-00A07", 1_920_383_410_176_i64, false, true, "S64GNE0R500124"),
          HostTypes::HardwareDisk.new("sda", "ST8000NM017B-2TJ103", 8_001_563_222_016_i64, true, false, "WWZ1ABCD"),
        ],
        nics: [
          HostTypes::HardwareNic.new("eno1", "3c:ec:ef:12:34:56", 10000, "ixgbe", true),
          HostTypes::HardwareNic.new("eno2", "3c:ec:ef:12:34:57", nil, "ixgbe", false),
        ],
        gpus: [
          HostTypes::HardwareGpu.new("0000:c4:00.0", "1a03", "2000", "ASPEED Technology, Inc. ASPEED Graphics Family"),
        ]
      )
    end

    def capacity : HostTypes::Capacity
      domains = @mutex.synchronize { @domains.values }
      HostTypes::Capacity.new(
        storage_path: Paths.host,
        disk_total_bytes: 2_000_000_000_000_i64,
        disk_free_bytes: 1_300_000_000_000_i64,
        disk_allocated_virtual_bytes: domains.sum(0_i64) { |domain| domain.disk_gb * 1024_i64 * 1024 * 1024 + fake_data_disk_bytes(domain.name) },
        memory_total_mb: 65_536_i64,
        memory_allocated_mb: domains.sum(0_i64, &.ram_mb),
        cpu_count: 32,
        vcpus_allocated: domains.sum(0, &.vcpus),
        scratch_free_bytes: 600_000_000_000_i64,
        cpu_model: "AMD EPYC 7443P 24-Core Processor",
        os_name: "Ubuntu 24.04.1 LTS",
        kernel_running: "6.8.0-45-generic",
        kernel_installed: "6.8.0-49-generic"
      )
    end

    def backup(request : HostTypes::BackupRequest, reporter : Jobs::Reporter) : HostTypes::BackupResult
      domain = fetch(request.vm_name)
      raise Error.new(RescueState.refusal(request.vm_name, "backing it up")) if rescue?(request.vm_name)
      started = Time.instant
      total = domain.disk_gb * 1024_i64 * 1024 * 1024 // 12
      reporter.phase("preparing")
      nap(0.4)
      reporter.check_cancelled!
      reporter.phase("compressing")
      steps = 5
      steps.times do |index|
        nap(0.3)
        reporter.progress("compressing", bytes_done: total * (index + 1) // steps, bytes_total: total, rate: 180_000_000_i64)
        reporter.check_cancelled!
      end
      reporter.phase("encrypting")
      nap(0.3)
      reporter.phase("uploading")
      steps.times do |index|
        nap(0.3)
        reporter.progress("uploading", bytes_done: total * (index + 1) // steps, bytes_total: total, rate: 60_000_000_i64)
        reporter.check_cancelled!
      end
      sha = Digest::SHA256.hexdigest("#{request.object_prefix}:#{total}")
      virtual = domain.disk_gb * 1024_i64 * 1024 * 1024
      checkpoint = nil.as(String?)
      parent = nil.as(HostTypes::ChainParent?)
      plan = request.chain
      entries = data_disks(request.vm_name).map do |disk_name, disk|
        size = disk.size_gb * 1024_i64 * 1024 * 1024
        Backups::Manifest::DiskEntry.new(disk_name, disk.target, "disk-#{disk_name}.qcow2.zst.age", size // 12, Digest::SHA256.hexdigest("#{request.object_prefix}:#{disk_name}"), size, size // 4)
      end
      if plan && plan.checkpoints && domain.up? && domain.snapshots.empty?
        checkpoint = Backups::Naming.checkpoint_name(request.object_prefix)
        if wanted = plan.parent
          held = @mutex.synchronize { @checkpoints[request.vm_name]? }
          sizes = entries.map { |entry| {entry.name, entry.virtual_size} }.sort
          earlier = wanted.pieces.last?.try(&.disks.map { |item| {item.name, item.virtual_size} }.sort)
          if held && held.checkpoint == wanted.checkpoint && held.object_prefix == wanted.object_prefix && wanted.virtual_size == virtual && earlier == sizes
            parent = wanted
            total = {total // 10, 1_i64}.max
            sha = Digest::SHA256.hexdigest("#{request.object_prefix}:#{total}")
            entries = entries.map { |entry| entry.copy_with(size_bytes: {entry.size_bytes // 10, 1_i64}.max) }
            reporter.log("taking a changes-only backup, just what changed since #{wanted.object_prefix}")
          else
            reporter.log("the last checkpoint doesn't match, taking a full backup instead")
          end
        end
      end
      extra = {"vcpus" => domain.vcpus.to_s, "ram_mb" => domain.ram_mb.to_s, "disk_gb" => domain.disk_gb.to_s}
      built = Backups::Manifest.build(request, S3::Upload.new(total, sha, 1), virtual, total, Time.utc, extra, checkpoint, parent, entries)
      manifest = built.to_text
      if made = checkpoint
        pieces = (parent.try(&.pieces) || [] of HostTypes::ChainPiece) + [built.piece(request.object_prefix)]
        full_at = parent.try(&.full_at) || Time.utc.to_unix
        @mutex.synchronize { @checkpoints[request.vm_name] = HostTypes::ChainParent.new(request.object_prefix, made, virtual, full_at, pieces) }
      else
        forget_checkpoint(request.vm_name)
      end
      reporter.log("backup uploaded to #{request.object_prefix}")
      HostTypes::BackupResult.new(request.object_prefix, total, sha, (Time.instant - started).total_milliseconds.to_i64, manifest)
    end

    def restore(request : HostTypes::RestoreRequest, reporter : Jobs::Reporter) : Nil
      reporter.phase("downloading")
      nap(0.6)
      reporter.check_cancelled!
      reporter.phase("decrypting")
      nap(0.3)
      reporter.phase("unpacking disk")
      nap(0.6)
      reporter.check_cancelled!
      if request.incremental?
        reporter.log("this backup builds on #{request.chain.size} earlier backups, restoring all #{request.chain.size + 1} in order, oldest first")
        request.chain.each_with_index do |piece, index|
          reporter.phase("applying changes (#{index + 2} of #{request.chain.size + 1})")
          raise Error.new("the backups in this chain have different disk sizes, so it can't be restored") unless piece.virtual_size == request.expected_virtual_size
          nap(0.1)
        end
      end
      case request.mode
      in .in_place?
        domain = fetch(request.target_vm_name)
        forget_checkpoint(request.target_vm_name)
        delete_all_snapshots(request.target_vm_name, reporter)
        domain.state = HostTypes::DomainState::ShutOff
        reporter.phase("starting #{request.target_vm_name}")
        nap(0.3)
        domain.state = HostTypes::DomainState::Running
      in .as_new?, .drill?
        raise Error.new("#{@name} already has a VM named #{request.target_vm_name}") if @mutex.synchronize { @domains.has_key?(request.target_vm_name) }
        source_disk = @mutex.synchronize { @domains[request.source_vm_name]?.try(&.disk_gb) } || 20_i64
        network = request.network
        mac = network.try(&.mac) || random_mac
        address = network.try(&.address) || "10.77.0.#{@random.rand(100..199)}"
        reporter.phase("creating the VM")
        nap(0.3)
        domain = FakeDomain.new(request.target_vm_name, new_uuid, HostTypes::DomainState::Running, request.vcpus, request.ram_mb, source_disk, mac.downcase, address)
        domain.console << boot_banner(request.target_vm_name)
        source_disks = data_disks(request.source_vm_name)
        @mutex.synchronize do
          @domains[request.target_vm_name] = domain
          unless request.data_disks.empty?
            restored = {} of String => FakeDataDisk
            request.data_disks.each_with_index do |data, index|
              target = source_disks[data.name]?.try(&.target) || "vd#{('b'.ord + index).chr}"
              restored[data.name] = FakeDataDisk.new(target, {(data.virtual_size + 1024_i64**3 - 1) // 1024_i64**3, 1_i64}.max, true)
            end
            @data_disks[request.target_vm_name] = restored
          end
        end
      end
      reporter.log("restored #{request.target_vm_name}")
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
      domain = @mutex.synchronize { @domains[name]? } || return ""
      text = domain.console.to_s
      text.bytesize > bytes ? text.byte_slice(text.bytesize - bytes).scrub : text
    end

    def console_read(name : String, offset : Int64) : {String, Int64}
      domain = @mutex.synchronize { @domains[name]? } || return {"", 0_i64}
      if domain.up?
        domain.console << "[#{"%10.6f" % (Time.instant - @booted_at).total_seconds}] fake: heartbeat from #{name} at #{Time.utc.to_s("%H:%M:%S")}\r\n"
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
      @booted_at = Time.instant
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
      domain = fetch(name)
      text = command.strip
      case text
      when "uname -a"
        ok("Linux #{name} 6.8.0-45-generic #45-Ubuntu SMP PREEMPT_DYNAMIC Fri Aug 30 12:02:04 UTC 2024 aarch64 aarch64 aarch64 GNU/Linux\n")
      when "uname -r"
        ok("6.8.0-45-generic\n")
      when "hostname", "hostname -s"
        ok("#{name}\n")
      when "whoami", "id -un"
        ok("root\n")
      when "id"
        ok("uid=0(root) gid=0(root) groups=0(root)\n")
      when "pwd"
        ok("/root\n")
      when "date"
        ok("#{Time.utc.to_s("%a %b %e %H:%M:%S UTC %Y")}\n")
      when "uptime"
        ok(" #{Time.utc.to_s("%H:%M:%S")} up 3 days,  4:12,  1 user,  load average: 0.08, 0.04, 0.01\n")
      when "cat /etc/os-release"
        ok("PRETTY_NAME=\"Ubuntu 24.04.1 LTS\"\nNAME=\"Ubuntu\"\nVERSION_ID=\"24.04\"\nVERSION=\"24.04.1 LTS (Noble Numbat)\"\nID=ubuntu\nID_LIKE=debian\n")
      when "cloud-init status --wait"
        ok("status: done\n")
      when "true", "netplan apply", GuestNet::Scripts::NM_ACTIVATE.strip
        ok("")
      when "false"
        HostTypes::ExecResult.new(1, "", "")
      when /\Aecho (.*)\z/
        ok("#{$1.strip("'\"")}\n")
      when "cat"
        ok(input || "")
      when /\Acat (\S+)\z/
        if file = domain.files[$1]?
          ok(file[0])
        else
          HostTypes::ExecResult.new(1, "", "cat: #{$1}: No such file or directory\n")
        end
      else
        HostTypes::ExecResult.new(127, "", "bash: line 1: #{text.split.first? || text}: command not found\n")
      end
    end

    private def command_line(argv : Array(String)) : String
      if argv.size >= 3 && {"/bin/bash", "bash", "/bin/sh", "sh"}.includes?(argv[0]) && {"-c", "-lc", "-ic"}.includes?(argv[1])
        argv[2]
      else
        argv.join(" ")
      end
    end

    private def ok(stdout : String) : HostTypes::ExecResult
      HostTypes::ExecResult.new(0, stdout, "")
    end

    private def fetch(name : String) : FakeDomain
      @mutex.synchronize { @domains[name]? } || raise NotFound.new("no VM named #{name} on #{@name}")
    end

    private def require_agent(name : String) : FakeDomain
      domain = fetch(name)
      raise AgentUnavailable.new("the guest agent on #{name} isn't answering") unless domain.up?
      domain
    end

    private def nap(seconds : Float64) : Nil
      scaled = seconds * sleep_scale
      if scaled > 0
        sleep scaled.seconds
      else
        Fiber.yield
      end
    end

    private def wobble(spread : Float64) : Float64
      (@random.next_float - 0.5) * 2 * spread
    end

    private def positive(base : Int32, spread : Int32) : Int64
      Math.max(0, base + @random.rand(-spread..spread)).to_i64
    end

    private def new_uuid : String
      UUID.random(@random).to_s
    end

    private def random_mac : String
      "52:54:00:%02x:%02x:%02x" % {@random.rand(256), @random.rand(256), @random.rand(256)}
    end

    private def boot_banner(name : String) : String
      "[    0.000000] Booting Linux on physical CPU 0x0000000000 [0x413fd0c1]\r\n[    4.218777] systemd[1]: Hostname set to <#{name}>.\r\n[    9.901233] cloud-init[702]: Cloud-init v. 24.1.3 running 'modules:final'\r\n[   10.402118] hotdish-fake login: \r\n"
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
        domain.tailscale_ip = "100.64.0.#{@domains.size + 10}" if state.up?
        @domains[name] = domain
      end
    end
  end
end
