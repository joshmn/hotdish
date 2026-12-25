require "json"
require "uri"
require "./numa_types"

module Hotdish
  module HostTypes
    CPU_WEIGHT_PER_VCPU =    100
    CPU_WEIGHT_MAX      = 10_000

    def self.cpu_shares(vcpus : Int32) : Int32
      (vcpus.clamp(1, CPU_WEIGHT_MAX // CPU_WEIGHT_PER_VCPU) * CPU_WEIGHT_PER_VCPU).to_i32
    end

    enum PowerAction
      Start
      Shutdown
      ForceOff
      Reboot
    end

    enum DomainState
      Running
      Blocked
      Paused
      Shutdown
      ShutOff
      Crashed
      Suspended
      Unknown

      def self.from_virsh(text : String) : DomainState
        case text.strip.downcase
        when "running"         then Running
        when "idle", "blocked" then Blocked
        when "paused"          then Paused
        when "in shutdown"     then Shutdown
        when "shut off"        then ShutOff
        when "crashed"         then Crashed
        when "pmsuspended"     then Suspended
        else                        Unknown
        end
      end

      def up? : Bool
        running? || blocked?
      end
    end

    record DomainInfo,
      name : String,
      uuid : String,
      state : DomainState,
      vcpus : Int32,
      max_memory_kb : Int64,
      memory_kb : Int64,
      autostart : Bool,
      persistent : Bool,
      macs : Array(String) = [] of String do
      include JSON::Serializable
    end

    record DiskUsage, mount : String, device : String, total_bytes : Int64, used_bytes : Int64 do
      include JSON::Serializable

      def percent : Float64
        total_bytes > 0 ? (used_bytes * 100.0 / total_bytes).round(1) : 0.0
      end
    end

    record GuestFilesystem, mount : String, type : String, total_bytes : Int64, used_bytes : Int64 do
      include JSON::Serializable

      def percent : Float64
        total_bytes > 0 ? (used_bytes * 100.0 / total_bytes).round(1) : 0.0
      end
    end

    record VmDiskUsage, name : String, host_bytes : Int64 do
      include JSON::Serializable
    end

    record NetRate, interface : String, rx_bps : Int64, tx_bps : Int64 do
      include JSON::Serializable
    end

    record Temperature, label : String, celsius : Float64, chip : String = "" do
      include JSON::Serializable
    end

    record RaidArray, name : String, state : String, degraded : Bool do
      include JSON::Serializable
    end

    record HostStats,
      ts : Int64,
      cpu_percent : Float64,
      cpu_count : Int32,
      memory_total_kb : Int64,
      memory_used_kb : Int64,
      load1 : Float64,
      load5 : Float64,
      load15 : Float64,
      uptime_seconds : Int64,
      disks : Array(DiskUsage),
      disk_read_bps : Int64,
      disk_write_bps : Int64,
      network : Array(NetRate),
      temperatures : Array(Temperature),
      raid : Array(RaidArray),
      libvirtd_up : Bool,
      swap_total_kb : Int64? = nil,
      swap_free_kb : Int64? = nil,
      hardware_corrupted_kb : Int64? = nil do
      include JSON::Serializable

      def memory_percent : Float64
        memory_total_kb > 0 ? (memory_used_kb * 100.0 / memory_total_kb).round(1) : 0.0
      end
    end

    record DomainStats,
      ts : Int64,
      name : String,
      state : DomainState,
      cpu_percent : Float64,
      vcpus : Int32,
      memory_total_kb : Int64,
      memory_used_kb : Int64?,
      disk_read_bps : Int64,
      disk_write_bps : Int64,
      net_rx_bps : Int64,
      net_tx_bps : Int64,
      crash_at : Int64? = nil,
      crash_kind : String? = nil,
      memory_rss_kb : Int64? = nil do
      include JSON::Serializable
    end

    record GuestInterface, name : String, mac : String?, addresses : Array(String) do
      include JSON::Serializable
    end

    record ExecResult, exit_code : Int32, stdout : String, stderr : String, timed_out : Bool = false do
      include JSON::Serializable

      def success? : Bool
        exit_code == 0 && !timed_out
      end
    end

    record Capacity,
      storage_path : String,
      disk_total_bytes : Int64,
      disk_free_bytes : Int64,
      disk_allocated_virtual_bytes : Int64,
      memory_total_mb : Int64,
      memory_allocated_mb : Int64,
      cpu_count : Int32,
      vcpus_allocated : Int32,
      scratch_free_bytes : Int64,
      cpu_model : String? = nil,
      os_name : String? = nil,
      kernel_running : String? = nil,
      kernel_installed : String? = nil do
      include JSON::Serializable
    end

    record HardwareDisk,
      name : String,
      model : String? = nil,
      size_bytes : Int64? = nil,
      rotational : Bool? = nil,
      nvme : Bool = false,
      serial : String? = nil do
      include JSON::Serializable
    end

    record HardwareNic,
      name : String,
      mac : String? = nil,
      speed_mbps : Int32? = nil,
      driver : String? = nil,
      up : Bool? = nil do
      include JSON::Serializable
    end

    record HardwareGpu,
      address : String,
      vendor_id : String,
      device_id : String,
      name : String? = nil do
      include JSON::Serializable
    end

    record Hardware,
      cpu_model : String? = nil,
      sockets : Int32? = nil,
      cores : Int32? = nil,
      threads : Int32? = nil,
      base_mhz : Float64? = nil,
      max_mhz : Float64? = nil,
      virtualization : Bool? = nil,
      sys_vendor : String? = nil,
      product_name : String? = nil,
      board_vendor : String? = nil,
      board_name : String? = nil,
      bios_version : String? = nil,
      bios_date : String? = nil,
      memory_total_bytes : Int64? = nil,
      dimm_count : Int32? = nil,
      memory_type : String? = nil,
      memory_speed_mts : Int32? = nil,
      ecc : Bool? = nil,
      disks : Array(HardwareDisk) = [] of HardwareDisk,
      nics : Array(HardwareNic) = [] of HardwareNic,
      gpus : Array(HardwareGpu) = [] of HardwareGpu do
      include JSON::Serializable
    end

    record ImageSpec,
      name : String,
      path : String,
      osinfo : String,
      family : String,
      arch : String,
      username : String,
      guest_agent_package : String,
      os_id : String = "",
      admin_group : String = "sudo",
      guest_agent_service : String = "qemu-guest-agent",
      unlock_guest_agent : Bool = false,
      network_renderer : String = "netplan",
      osinfo_fallback : String = "",
      uefi : Bool = false,
      source_url : String = "",
      checksum_url : String = "",
      checksum : String = "" do
      include JSON::Serializable
    end

    record AddressSpec,
      address : String,
      prefix : Int32,
      gateway : String,
      dns : Array(String),
      on_link : Bool = false,
      routed : Bool = false do
      include JSON::Serializable

      def ipv6? : Bool
        address.includes?(':')
      end
    end

    record NetworkSpec,
      bridge : String,
      mac : String,
      address : String,
      prefix : Int32,
      gateway : String,
      dns : Array(String),
      on_link : Bool = false,
      routed : Bool = false,
      ipv6 : AddressSpec? = nil,
      extra : Array(AddressSpec) = [] of AddressSpec do
      include JSON::Serializable

      def main : AddressSpec
        AddressSpec.new(address, prefix, gateway, dns, on_link, routed)
      end

      def entries : Array(AddressSpec)
        list = [main]
        ipv6.try { |lead| list << lead }
        list.concat(extra)
        list
      end

      def ordered : Array(AddressSpec)
        all = entries
        all.reject(&.ipv6?) + all.select(&.ipv6?)
      end

      def addresses : Array(String)
        entries.map(&.address)
      end

      def uses_ipv6? : Bool
        entries.any?(&.ipv6?)
      end

      def routed_ipv6 : Array(String)
        entries.select { |entry| entry.ipv6? && entry.routed }.map(&.address)
      end
    end

    record StartupScript, name : String, body : String do
      include JSON::Serializable
    end

    record FirewallRule,
      protocol : String,
      port_from : Int32? = nil,
      port_to : Int32? = nil,
      source : String = "any" do
      include JSON::Serializable
    end

    record Shaping, inbound : Bool = true, outbound : Bool = true, missing : Array(String) = [] of String do
      include JSON::Serializable

      def directions(limits : VmLimits) : Array(String)
        blocked = [] of String
        blocked << "download" if limits.net_in_mbit > 0 && !inbound
        blocked << "upload" if limits.net_out_mbit > 0 && !outbound
        blocked
      end

      def problem(host_name : String, limits : VmLimits) : String?
        blocked = directions(limits)
        return if blocked.empty?
        "#{host_name} can't limit #{blocked.join(" or ")} speed, its kernel is missing #{missing.join(", ")}"
      end
    end

    record VmLimits,
      disk_read_mbps : Int32 = 0,
      disk_write_mbps : Int32 = 0,
      disk_read_iops : Int32 = 0,
      disk_write_iops : Int32 = 0,
      net_in_mbit : Int32 = 0,
      net_out_mbit : Int32 = 0,
      net_in_burst_mb : Int32 = 0,
      net_out_burst_mb : Int32 = 0 do
      include JSON::Serializable

      def none? : Bool
        disk_read_mbps == 0 && disk_write_mbps == 0 && disk_read_iops == 0 && disk_write_iops == 0 && net_in_mbit == 0 && net_out_mbit == 0
      end

      def within(shaping : Shaping) : VmLimits
        result = self
        result = result.copy_with(net_in_mbit: 0, net_in_burst_mb: 0) unless shaping.inbound
        result = result.copy_with(net_out_mbit: 0, net_out_burst_mb: 0) unless shaping.outbound
        result
      end

      def read_bytes_per_second : Int64
        disk_read_mbps.to_i64 * 1_000_000
      end

      def write_bytes_per_second : Int64
        disk_write_mbps.to_i64 * 1_000_000
      end

      def self.kib_per_second(mbit : Int32) : Int64
        return 0_i64 if mbit <= 0
        {(mbit.to_i64 * 1_000_000 // 8 // 1024), 1_i64}.max
      end

      def self.kib(mb : Int32) : Int64
        mb <= 0 ? 0_i64 : mb.to_i64 * 1_000_000 // 1024
      end
    end

    record ProvisionSpec,
      name : String,
      vcpus : Int32,
      ram_mb : Int64,
      disk_gb : Int64,
      image : ImageSpec,
      network : NetworkSpec,
      username : String,
      ssh_keys : Array(String),
      hotdish_public_key : String,
      tailscale_auth_key : String?,
      startup_scripts : Array(StartupScript),
      virt_type : String,
      firewall_rules : Array(FirewallRule)? = nil,
      password_hash : String? = nil,
      ssh_password : Bool = false,
      limits : VmLimits? = nil,
      watchdog : Bool = false,
      data_disks : Array(DataDisk) = [] of DataDisk,
      cpu_mode : String = "host-model",
      return_memory : Bool = true,
      numa : NumaPin? = nil do
      include JSON::Serializable
    end

    record S3Target,
      endpoint : String,
      region : String,
      bucket : String,
      prefix : String,
      access_key : String,
      secret_key : String,
      path_style : Bool do
      include JSON::Serializable
    end

    record TransferOptions, concurrency : Int32 = 0, part_mib : Int32 = 64, upload_kib : Int32 = 0, download_kib : Int32 = 0 do
      include JSON::Serializable

      def workers : Int32
        concurrency.clamp(1, 8)
      end

      def requests : Int32
        concurrency.zero? ? 64 : concurrency.clamp(1, 256)
      end

      def part_bytes : Int64
        part_mib.clamp(8, 64).to_i64 * 1024 * 1024
      end
    end

    record SftpTarget, host : String, port : Int32, user : String, directory : String, private_key : String, host_key : String do
      include JSON::Serializable
    end

    record BackupTarget, id : Int64, name : String, s3 : S3Target? = nil, sftp : SftpTarget? = nil, transfer : TransferOptions = TransferOptions.new do
      include JSON::Serializable

      def self.legacy(target : S3Target) : BackupTarget
        new(0_i64, "S3 backups", target)
      end

      def legacy? : Bool
        id == 0 && transfer == TransferOptions.new
      end

      def prefix : String
        s3.try(&.prefix) || ssh.directory
      end

      def ssh : SftpTarget
        sftp || raise ArgumentError.new("this destination requires SFTP settings")
      end

      def key(path : String) : String
        return path if id == 0
        relative = path.split('/').last(3).join("/")
        prefix.empty? ? relative : "#{prefix}/#{relative}"
      end
    end

    record BackupCopy, id : Int64, success : Bool do
      include JSON::Serializable
    end

    record ChainDisk,
      name : String,
      sha256 : String,
      size_bytes : Int64,
      virtual_size : Int64,
      source_bytes : Int64 do
      include JSON::Serializable

      def self.same?(left : Array(ChainDisk), right : Array(ChainDisk)) : Bool
        return false unless left.size == right.size
        left.sort_by(&.name).zip(right.sort_by(&.name)).all? { |(a, b)| a.name == b.name && a.sha256 == b.sha256 && a.size_bytes == b.size_bytes }
      end
    end

    record ChainPiece,
      object_prefix : String,
      sha256 : String,
      size_bytes : Int64,
      virtual_size : Int64,
      source_bytes : Int64,
      disks : Array(ChainDisk) = [] of ChainDisk do
      include JSON::Serializable

      def disk(name : String) : ChainDisk?
        disks.find { |item| item.name == name }
      end
    end

    record ChainParent,
      object_prefix : String,
      checkpoint : String,
      virtual_size : Int64,
      full_at : Int64,
      pieces : Array(ChainPiece) do
      include JSON::Serializable
    end

    record ChainPlan,
      checkpoints : Bool,
      parent : ChainParent? = nil do
      include JSON::Serializable
    end

    record BackupRequest,
      vm_name : String,
      object_prefix : String,
      s3 : S3Target?,
      age_recipient : String,
      manifest_extra : Hash(String, String),
      chain : ChainPlan? = nil,
      stream : Bool = false,
      destinations : Array(BackupTarget) = [] of BackupTarget do
      include JSON::Serializable

      def targets : Array(BackupTarget)
        return destinations unless destinations.empty?
        [BackupTarget.legacy(s3 || raise ArgumentError.new("missing backup destinations"))]
      end
    end

    record BackupResult,
      object_prefix : String,
      size_bytes : Int64,
      sha256 : String,
      duration_ms : Int64,
      manifest : String,
      copies : Array(BackupCopy) = [] of BackupCopy do
      include JSON::Serializable
    end

    enum RestoreMode
      InPlace
      AsNew
      Drill
    end

    record RestoreUrls,
      objects : Hash(String, String),
      expires_at : Int64,
      pieces : Hash(String, String) = {} of String => String,
      piece_objects : Hash(String, Hash(String, String)) = {} of String => Hash(String, String),
      download_kib : Int32 = 0 do
      include JSON::Serializable

      def secrets : Array(String)
        found = [] of String
        (objects.values + pieces.values + piece_objects.values.flat_map(&.values)).each do |url|
          found << url
          uri = URI.parse(url)
          uri.query.try { |query| found << query }
          uri.query_params["X-Amz-Signature"]?.try { |signature| found << signature }
        end
        found.reject(&.empty?).uniq.sort_by! { |text| -text.size }
      end
    end

    record RestoreRequest,
      mode : RestoreMode,
      source_vm_name : String,
      target_vm_name : String,
      object_prefix : String,
      s3 : S3Target?,
      age_identity : String,
      network : NetworkSpec?,
      vcpus : Int32,
      ram_mb : Int64,
      osinfo : String,
      virt_type : String,
      expected_sha256 : String,
      expected_size_bytes : Int64,
      expected_virtual_size : Int64,
      expected_source_bytes : Int64,
      urls : RestoreUrls? = nil,
      chain : Array(ChainPiece) = [] of ChainPiece,
      data_disks : Array(RestoreDisk) = [] of RestoreDisk,
      guest_network : String = "netplan",
      wait_for_agent : Bool = true,
      destination : BackupTarget? = nil do
      include JSON::Serializable

      def incremental? : Bool
        !chain.empty?
      end

      def target_piece : ChainPiece
        ChainPiece.new(object_prefix, expected_sha256, expected_size_bytes, expected_virtual_size, expected_source_bytes)
      end
    end

    record SnapshotInfo,
      name : String,
      description : String,
      created_at : Int64,
      domain_state : String,
      disk_bytes : Int64 do
      include JSON::Serializable
    end

    record DataDisk,
      name : String,
      size_gb : Int64,
      target : String? = nil,
      formatted : Bool = false do
      include JSON::Serializable
    end

    record DiskAttach,
      target : String,
      live : Bool do
      include JSON::Serializable
    end

    record RestoreDisk,
      name : String,
      object : String,
      sha256 : String,
      size_bytes : Int64,
      virtual_size : Int64,
      source_bytes : Int64 do
      include JSON::Serializable
    end

    record RescueSpec,
      username : String,
      password : String,
      ssh_keys : Array(String),
      image : ImageSpec,
      network : NetworkSpec?,
      virt_type : String do
      include JSON::Serializable

      def to_s(io : IO) : Nil
        io << "RescueSpec(username: " << username << ", image: " << image.name << ")"
      end

      def inspect(io : IO) : Nil
        to_s(io)
      end
    end

    record PendingUpdates, count : Int32, security_count : Int32, reboot_required : Bool, packages : Array(String) do
      include JSON::Serializable
    end

    record SmartReport, device : String, healthy : Bool, summary : String do
      include JSON::Serializable
    end

    record HardeningCheck, key : String, label : String, ok : Bool, detail : String, fix : String? = nil do
      include JSON::Serializable
    end

    record VmFeatures,
      discard : Bool = false,
      rng : Bool = false,
      cpu_weight : Bool = false,
      crash_recovery : Bool = false,
      running : Bool = false,
      pending_restart : Bool = false do
      include JSON::Serializable

      def complete? : Bool
        discard && rng && cpu_weight && crash_recovery
      end
    end

    CPU_MODES = {"host-model", "host-passthrough"}

    record VmSetup,
      vcpus : Int32,
      ram_mb : Int64,
      cpu_mode : String,
      cpu_model : String? = nil,
      watchdog : Bool = false,
      rng : Bool = false,
      discard : Bool = false,
      crash_recovery : Bool = false,
      return_memory : Bool = false,
      disks : Array(String) = [] of String,
      placement : CpuPlacement = CpuPlacement.new do
      include JSON::Serializable

      def passthrough? : Bool
        cpu_mode == "host-passthrough"
      end

      def numa_node(nodes : Array(NumaNode)) : NumaNode?
        placement.node(nodes, vcpus)
      end
    end

    record VmConfig,
      saved : VmSetup,
      running : VmSetup?,
      autostart : Bool,
      kvm : Bool,
      numa_nodes : Array(NumaNode)? = nil do
      include JSON::Serializable
    end

    record VmConfigChange,
      cpu_mode : String? = nil,
      watchdog : Bool? = nil,
      autostart : Bool? = nil,
      return_memory : Bool? = nil,
      numa : NumaPin? = nil do
      include JSON::Serializable

      def empty? : Bool
        cpu_mode.nil? && watchdog.nil? && autostart.nil? && return_memory.nil? && numa.nil?
      end
    end
  end
end
