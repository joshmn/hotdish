require "../host"
require "../shell"
require "./parsers/procfs"
require "./parsers/diskstats"
require "./parsers/net_dev"
require "./parsers/df"
require "./parsers/mdstat"
require "./parsers/hwmon"

module Hotdish
  class LocalHost < Host
    class HostSampler
      record Previous, at : Time::Instant, cpu : Parsers::ProcFs::CpuTimes, disk : Parsers::Diskstats::Counters, network : Hash(String, Parsers::NetDev::Counters)

      property proc_root : String = "/proc"
      property sys_root : String = "/sys"

      def initialize
        @mutex = Mutex.new
        @previous = nil.as(Previous?)
      end

      def sample(libvirtd_up : Bool, at : Time::Instant = Time.instant, now : Time = Time.utc) : HostTypes::HostStats
        stat = read("stat")
        cpu = Parsers::ProcFs.cpu_times(stat)
        memory = Parsers::ProcFs.memory(read("meminfo"))
        load = Parsers::ProcFs.load(read("loadavg"))
        disk = Parsers::Diskstats.totals(Parsers::Diskstats.parse(read("diskstats")))
        network = Parsers::NetDev.parse(read("net/dev"))
        previous = @mutex.synchronize do
          before = @previous
          @previous = Previous.new(at, cpu, disk, network)
          before
        end
        elapsed = previous ? (at - previous.at).total_seconds : 0.0
        HostTypes::HostStats.new(
          ts: now.to_unix,
          cpu_percent: cpu_percent(previous.try(&.cpu), cpu),
          cpu_count: Math.max(1, stat.lines.count(&.matches?(/\Acpu\d+\s/))),
          memory_total_kb: memory.total_kb,
          memory_used_kb: memory.total_kb - memory.available_kb,
          load1: load.load1,
          load5: load.load5,
          load15: load.load15,
          uptime_seconds: Parsers::ProcFs.uptime(read("uptime")),
          disks: disks,
          disk_read_bps: rate(previous.try(&.disk.read_bytes), disk.read_bytes, elapsed),
          disk_write_bps: rate(previous.try(&.disk.write_bytes), disk.write_bytes, elapsed),
          network: net_rates(previous.try(&.network), network, elapsed),
          temperatures: Parsers::Hwmon.read(File.join(sys_root, "class", "hwmon")),
          raid: raid,
          libvirtd_up: libvirtd_up,
          swap_total_kb: memory.swap_total_kb,
          swap_free_kb: memory.swap_free_kb,
          hardware_corrupted_kb: memory.hardware_corrupted_kb
        )
      end

      private def read(file : String) : String
        File.read(File.join(proc_root, file))
      end

      private def disks : Array(HostTypes::DiskUsage)
        result = Shell.run("df", ["-B1", "--output=source,fstype,size,used,target"], env: {"LC_ALL" => "C"}, timeout: 10.seconds)
        Parsers::Df.parse(result.stdout)
      end

      private def raid : Array(HostTypes::RaidArray)
        Parsers::Mdstat.parse(read("mdstat"))
      rescue File::Error
        [] of HostTypes::RaidArray
      end

      private def cpu_percent(previous : Parsers::ProcFs::CpuTimes?, current : Parsers::ProcFs::CpuTimes) : Float64
        return 0.0 unless previous
        total = current.total - previous.total
        return 0.0 unless total > 0
        idle = current.idle - previous.idle
        ((total - idle) * 100.0 / total).clamp(0.0, 100.0).round(1)
      end

      private def rate(before : Int64?, after : Int64, elapsed : Float64) : Int64
        return 0_i64 unless before && elapsed > 0 && after >= before
        ((after - before) / elapsed).to_i64
      end

      private def net_rates(previous : Hash(String, Parsers::NetDev::Counters)?, current : Hash(String, Parsers::NetDev::Counters), elapsed : Float64) : Array(HostTypes::NetRate)
        current.map do |name, counters|
          before = previous.try(&.[name]?)
          HostTypes::NetRate.new(name, rate(before.try(&.rx_bytes), counters.rx_bytes, elapsed), rate(before.try(&.tx_bytes), counters.tx_bytes, elapsed))
        end
      end
    end
  end
end
