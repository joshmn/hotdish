require "../../host_cache"

module Hotdish
  module Monitoring
    module HostHealth
      record Reading, name : String, status : String, value : String, detail : String, percent : Float64? = nil do
        include JSON::Serializable
      end

      record Report, checked_at : Int64, sampled_at : Int64?, smart_at : Int64?, status : String,
        readings : Array(Reading), ram_percent : Float64? = nil, disk_percent : Float64? = nil do
        include JSON::Serializable
      end

      class Assessment
        @readings = [] of Reading
        @ram_percent : Float64?
        @disk_percent : Float64?
        @smart_at : Int64?

        def initialize(@host_id : Int64, @now : Int64)
        end

        def call : Report
          kind, status = Hotdish.db.reader.query_one("SELECT kind, status FROM hosts WHERE id = ?", @host_id, as: {String, String})
          latest = Monitoring.store.latest_host(@host_id)
          if kind == "remote"
            return unavailable("Offline", "The agent is offline.", latest) if status == "offline"
            return unavailable("Catching up", "Wait for the agent to finish reconnecting.", latest) if status == "catching_up"
            return unavailable("Disconnected", "The panel has no connection to the agent.", latest) unless Remote::Controller.registry.remote?(@host_id).try(&.online?)
          end
          return unavailable("No sample", "The panel is waiting for the first host sample.", nil) unless latest
          unless (@now - latest.received_at).in?(0_i64..ObservedHosts.fresh_seconds)
            return unavailable("Stale sample", "The panel has no recent host sample.", latest)
          end
          stats = latest.stats
          memory(stats)
          disks(stats)
          drives
          system(stats)
          Report.new(@now, latest.received_at, @smart_at, overall, @readings, @ram_percent, @disk_percent)
        end

        private def unavailable(value : String, detail : String, latest : Store::LatestHost?) : Report
          @readings << Reading.new("Host data", "unknown", value, detail)
          Report.new(@now, latest.try(&.received_at), nil, "unknown", @readings)
        end

        private def overall : String
          return "failed" if @readings.any? { |item| item.status == "failed" }
          return "warning" if @readings.any? { |item| item.status == "warning" }
          return "partial" if @readings.any? { |item| item.status == "unknown" }
          "passed"
        end

        private def memory(stats : HostTypes::HostStats) : Nil
          total = stats.memory_total_kb
          used = stats.memory_used_kb
          if total > 0 && used.in?(0_i64..total)
            limit = Rules.find("host_ram").try(&.threshold) || Conditions::HostRam::DEFAULT_RAM_PERCENT
            percent = stats.memory_percent
            @ram_percent = percent
            detail = "#{kb(total - used)} available of #{kb(total)}. Warning above #{number(limit)}%."
            @readings << Reading.new("RAM", percent > limit ? "warning" : "passed", "#{number(percent)}% used", detail, percent)
          else
            @readings << Reading.new("RAM", "unknown", "Unavailable", "The host didn't report usable memory totals.")
          end
          if corrupted = stats.hardware_corrupted_kb
            @readings << Reading.new("Memory errors", corrupted > 0 ? "failed" : "passed", "#{kb(corrupted)} affected", "Memory the kernel marked as corrupted.")
          else
            @readings << Reading.new("Memory errors", "info", "Not reported", "No hardware corruption counter in this sample.")
          end
          if (swap = stats.swap_total_kb) && (free = stats.swap_free_kb) && free.in?(0_i64..swap)
            value = swap.zero? ? "Off" : "#{kb(swap - free)} used"
            @readings << Reading.new("Swap", "info", value, "#{kb(swap)} configured.")
          end
        end

        private def disks(stats : HostTypes::HostStats) : Nil
          limit = Rules.find("host_disk").try(&.threshold) || Conditions::HostDisk::DEFAULT_DISK_PERCENT
          if stats.disks.empty?
            @readings << Reading.new("Disk space", "unknown", "Unavailable", "No filesystems reported.")
          end
          stats.disks.each do |disk|
            if disk.total_bytes <= 0 || disk.used_bytes < 0
              @readings << Reading.new(disk.mount, "unknown", "Unavailable", "No usable disk totals for #{disk.device}.")
              next
            end
            percent = disk.percent
            @disk_percent = Math.max(@disk_percent || 0.0, percent)
            status = disk.used_bytes >= disk.total_bytes ? "failed" : (percent > limit ? "warning" : "passed")
            free = Math.max(0_i64, disk.total_bytes - disk.used_bytes)
            detail = "#{Monitoring.bytes_text(free)} free of #{Monitoring.bytes_text(disk.total_bytes)} on #{disk.device}. Warning above #{number(limit)}%."
            @readings << Reading.new(disk.mount, status, "#{number(percent)}% used", detail, percent)
          end
          @readings << Reading.new("Disk I/O", "info", "#{Monitoring.bytes_text(stats.disk_read_bps)}/s read", "#{Monitoring.bytes_text(stats.disk_write_bps)}/s written.")
          stats.raid.each do |array|
            @readings << Reading.new("RAID #{array.name}", array.degraded ? "failed" : "passed", array.degraded ? "Degraded" : "Healthy", array.state)
          end
        end

        private def drives : Nil
          cache = Monitoring.store.smart(@host_id)
          reports = cache.try(&.reports)
          at = cache.try(&.checked_at)
          if (saved = HostCache.smart(@host_id)) && (!at || saved[1] > at)
            reports, at = saved
          end
          @smart_at = at
          if reports.nil? || at.nil? || reports.empty?
            @readings << Reading.new("Drive health", "unknown", "Unavailable", "No SMART reports available.")
            return
          end
          if !(@now - at).in?(0_i64..(SmartRefresh::SMART_REFRESH + SmartRefresh::SMART_RETRY))
            @readings << Reading.new("Drive health", "unknown", "Stale report", "The last SMART report is out of date.")
            return
          end
          reports.each do |drive|
            @readings << Reading.new("SMART #{drive.device}", drive.healthy ? "passed" : "failed", drive.healthy ? "Healthy" : "Failing", drive.summary)
          end
        end

        private def system(stats : HostTypes::HostStats) : Nil
          cpu = stats.cpu_percent
          busy = stats.cpu_count > 0 && stats.load15 > stats.cpu_count
          load = "Load over 1, 5 and 15 minutes on #{stats.cpu_count} threads is #{stats.load1}, #{stats.load5} and #{stats.load15}."
          @readings << Reading.new("CPU", busy ? "warning" : "passed", "#{number(cpu)}% used", load, cpu)
          if sensor = stats.temperatures.max_by?(&.celsius)
            @readings << Reading.new("Temperature", "info", "#{number(sensor.celsius)} C", "Hottest sensor is #{sensor.label}.")
          else
            @readings << Reading.new("Temperature", "info", "Not reported", "No temperature sensors in this sample.")
          end
          @readings << Reading.new("libvirt", stats.libvirtd_up ? "passed" : "failed", stats.libvirtd_up ? "Running" : "Unavailable", stats.libvirtd_up ? "VM management service." : "Running VMs may still be up. Check the service before changing VMs.")
        end

        private def kb(value : Int64) : String
          ByteSize.new(value.to_f * 1024).compact
        end

        private def number(value : Float64) : String
          value.round(1).to_s.chomp(".0")
        end
      end
    end
  end
end
