require "../../../src/hotdish/host"

module MonitoringSpec
  class StubHost < Hotdish::Host
    property? up : Bool = true
    property stats : Hotdish::HostTypes::HostStats
    property domains : Array(Hotdish::HostTypes::DomainStats) = [] of Hotdish::HostTypes::DomainStats
    property pings = {} of String => Bool
    property filesystems = {} of String => Array(Hotdish::HostTypes::GuestFilesystem)?
    property disk_usage = [] of Hotdish::HostTypes::VmDiskUsage
    property smart_reports = [] of Hotdish::HostTypes::SmartReport
    property? fail_stats : Bool = false
    property? hang_stats : Bool = false
    property? hang_ping : Bool = false
    getter smart_calls = 0
    getter stats_calls = 0
    getter ping_calls = [] of String

    def initialize(id : Int64 = 1_i64, name : String = "local")
      super(id, name)
      @stats = MonitoringSpec.host_stats
    end

    def online? : Bool
      @up
    end

    def host_stats : Hotdish::HostTypes::HostStats
      @stats_calls += 1
      sleep 30.seconds if @hang_stats
      raise Hotdish::Host::Error.new("stats failed") if @fail_stats
      @stats
    end

    def domain_stats : Array(Hotdish::HostTypes::DomainStats)
      sleep 30.seconds if @hang_stats
      @domains
    end

    def agent_ping(name : String) : Bool
      @ping_calls << name
      sleep 30.seconds if @hang_ping
      @pings.fetch(name, true)
    end

    def guest_filesystems(name : String) : Array(Hotdish::HostTypes::GuestFilesystem)?
      @filesystems[name]?
    end

    def vm_disk_usage : Array(Hotdish::HostTypes::VmDiskUsage)
      @disk_usage
    end

    def smart : Array(Hotdish::HostTypes::SmartReport)
      @smart_calls += 1
      @smart_reports
    end

    def list_domains : Array(Hotdish::HostTypes::DomainInfo)
      [] of Hotdish::HostTypes::DomainInfo
    end

    def domain(name : String) : Hotdish::HostTypes::DomainInfo?
      nil
    end

    def provision(spec : Hotdish::HostTypes::ProvisionSpec, reporter : Hotdish::Jobs::Reporter) : String
      ""
    end

    def power(name : String, action : Hotdish::HostTypes::PowerAction) : Nil
    end

    def set_resources(name : String, vcpus : Int32?, ram_mb : Int64?) : Nil
    end

    def grow_disk(name : String, disk_gb : Int64) : Nil
    end

    def remove_domain(name : String) : Nil
    end

    def set_ip_filter(name : String, mac : String, addresses : Array(String)) : Nil
    end

    def adopt_info(name : String) : Hotdish::HostTypes::DomainInfo
      raise Hotdish::Host::NotFound.new(name)
    end

    def exec(name : String, argv : Array(String), input : String? = nil, timeout : Time::Span = 60.seconds) : Hotdish::HostTypes::ExecResult
      Hotdish::HostTypes::ExecResult.new(0, "", "")
    end

    def write_file(name : String, path : String, content : String, mode : Int32 = 0o644) : Nil
    end

    def guest_interfaces(name : String) : Array(Hotdish::HostTypes::GuestInterface)
      [] of Hotdish::HostTypes::GuestInterface
    end

    def capacity : Hotdish::HostTypes::Capacity
      Hotdish::HostTypes::Capacity.new("/var/lib/hotdish", 0_i64, 0_i64, 0_i64, 0_i64, 0_i64, 1, 0, 0_i64)
    end

    def backup(request : Hotdish::HostTypes::BackupRequest, reporter : Hotdish::Jobs::Reporter) : Hotdish::HostTypes::BackupResult
      raise Hotdish::Host::Error.new("not supported")
    end

    def restore(request : Hotdish::HostTypes::RestoreRequest, reporter : Hotdish::Jobs::Reporter) : Nil
    end

    def cancel_domain_job(name : String) : Nil
    end

    def refresh_image(image : Hotdish::HostTypes::ImageSpec, source_url : String, checksum_url : String, reporter : Hotdish::Jobs::Reporter) : String
      ""
    end

    def console_log(name : String, bytes : Int32 = 65536) : String
      ""
    end

    def console_read(name : String, offset : Int64) : {String, Int64}
      {"", offset}
    end

    def open_serial(name : String) : IO
      IO::Memory.new
    end

    def open_vnc(name : String) : IO
      IO::Memory.new
    end

    def pending_updates : Hotdish::HostTypes::PendingUpdates
      Hotdish::HostTypes::PendingUpdates.new(0, 0, false, [] of String)
    end

    def apt_upgrade(reporter : Hotdish::Jobs::Reporter) : Nil
    end

    def reboot_host : Nil
    end

    def hardening : Array(Hotdish::HostTypes::HardeningCheck)
      [] of Hotdish::HostTypes::HardeningCheck
    end

    def journal(lines : Int32 = 500) : String
      ""
    end
  end

  def self.host_stats(
    cpu : Float64 = 10.0,
    memory_used_kb : Int64 = 4_000_000,
    memory_total_kb : Int64 = 10_000_000,
    disks : Array(Hotdish::HostTypes::DiskUsage) = [Hotdish::HostTypes::DiskUsage.new("/", "/dev/sda1", 100_i64, 40_i64)],
    raid : Array(Hotdish::HostTypes::RaidArray) = [] of Hotdish::HostTypes::RaidArray,
    libvirtd_up : Bool = true,
    load1 : Float64 = 0.5,
    temperatures : Array(Hotdish::HostTypes::Temperature) = [] of Hotdish::HostTypes::Temperature,
  ) : Hotdish::HostTypes::HostStats
    Hotdish::HostTypes::HostStats.new(
      ts: Time.utc.to_unix,
      cpu_percent: cpu,
      cpu_count: 4,
      memory_total_kb: memory_total_kb,
      memory_used_kb: memory_used_kb,
      load1: load1,
      load5: 0.4,
      load15: 0.3,
      uptime_seconds: 1000_i64,
      disks: disks,
      disk_read_bps: 1000_i64,
      disk_write_bps: 2000_i64,
      network: [
        Hotdish::HostTypes::NetRate.new("eth0", 5000_i64, 3000_i64),
        Hotdish::HostTypes::NetRate.new("lo", 900_i64, 900_i64),
      ],
      temperatures: temperatures,
      raid: raid,
      libvirtd_up: libvirtd_up
    )
  end

  def self.domain_stats(name : String, state : Hotdish::HostTypes::DomainState = Hotdish::HostTypes::DomainState::Running, cpu : Float64 = 5.0) : Hotdish::HostTypes::DomainStats
    Hotdish::HostTypes::DomainStats.new(
      ts: Time.utc.to_unix,
      name: name,
      state: state,
      cpu_percent: cpu,
      vcpus: 2,
      memory_total_kb: 2_000_000_i64,
      memory_used_kb: 500_000_i64,
      disk_read_bps: 10_i64,
      disk_write_bps: 20_i64,
      net_rx_bps: 30_i64,
      net_tx_bps: 40_i64
    )
  end
end
