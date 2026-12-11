require "./records"
require "../params"
require "./vm_presenter"

module Hotdish
  module Web
    module Presenters
      module CapacityPresenter
        GIB         = VMs::Capacity::GIB
        MAX_FITS    =      99
        STALE       = 300_i64
        NEARLY_FULL =    85.0
        MB          = 1024_i64 * 1024

        record Measure, given : Int64, used : Int64?, total : Int64, limit : Int64 do
          def given_percent : Float64
            percent_of(given)
          end

          def used_percent : Float64?
            used.try { |value| percent_of(value) }
          end

          def over_limit? : Bool
            given > limit
          end

          def used_width : Float64
            used_percent || 0.0
          end

          def idle_width : Float64
            (given_percent - used_width).clamp(0.0, 100.0).round(1)
          end

          def busy? : Bool
            used.try { |value| total > 0 && value * 100.0 / total >= 90.0 } || false
          end

          def physical_percent : Float64?
            used.try { |value| total > 0 ? (value * 100.0 / total).round(1) : nil }
          end

          def nearly_full? : Bool
            physical_percent.try(&.>= NEARLY_FULL) || false
          end

          def free : Int64
            used.try { |value| {total - value, 0_i64}.max } || total
          end

          private def percent_of(value : Int64) : Float64
            return 0.0 if limit <= 0
            (value * 100.0 / limit).clamp(0.0, 100.0).round(1)
          end
        end

        record Preset, key : String, label : String, vcpus : Int32, ram_mb : Int64, disk_gb : Int64

        record HostRoom,
          host_id : Int64,
          vcpus : Measure,
          ram_mb : Measure,
          disk_bytes : Measure,
          free_ipv4 : Int32,
          fits : Int32,
          limited_by : String?,
          accepts_new_vms : Bool,
          checked_at : Int64 do
          def stale?(now : Int64 = Time.utc.to_unix) : Bool
            now - checked_at > STALE
          end
        end

        def self.preset(key : String = "medium") : Preset
          found = VMPresenter::SIZE_PRESETS.find { |entry| entry[0] == key } || VMPresenter::SIZE_PRESETS[1]
          Preset.new(found[0], found[1], found[2], Params.ram_mb(found[3]) || 0_i64, Params.disk_gb(found[4]) || 0_i64)
        end

        def self.for_host(host_id : Int64, accepts_new_vms : Bool = true, preset : Preset = preset) : HostRoom?
          latest = Monitoring.store.capacity(host_id)
          return unless latest
          build(host_id, latest.capacity, latest.at, Monitoring.latest_host(host_id), VMs::Capacity.pending(host_id), VMs::IpPool.free_count(host_id), accepts_new_vms, preset)
        end

        def self.build(host_id : Int64, cap : HostTypes::Capacity, checked_at : Int64, stats : HostTypes::HostStats?, pending : VMs::Capacity::Pending, free_ipv4 : Int32, accepts_new_vms : Bool, preset : Preset) : HostRoom
          vcpus = Measure.new(
            (cap.vcpus_allocated + pending.vcpus).to_i64,
            stats.try { |current| (current.cpu_percent * cap.cpu_count / 100.0).round.to_i64 },
            cap.cpu_count.to_i64,
            VMs::Capacity.vcpu_limit(cap).to_i64
          )
          ram = Measure.new(
            cap.memory_allocated_mb + pending.ram_mb,
            stats.try { |current| current.memory_used_kb // 1024 },
            cap.memory_total_mb,
            VMs::Capacity.ram_limit_mb(cap)
          )
          disk = Measure.new(
            cap.disk_allocated_virtual_bytes + pending.disk_gb * GIB,
            cap.disk_total_bytes - cap.disk_free_bytes,
            cap.disk_total_bytes,
            VMs::Capacity.disk_limit_bytes(cap)
          )
          room = {
            "vCPUs"          => headroom(vcpus, preset.vcpus.to_i64),
            "memory"         => headroom(ram, preset.ram_mb),
            "disk"           => headroom(disk, preset.disk_gb * GIB),
            "IPv4 addresses" => free_ipv4,
          }
          fits, limited_by = room.min_by { |_, count| count }.try { |(name, count)| {count, name} } || {0, nil}
          HostRoom.new(host_id, vcpus, ram, disk, free_ipv4, fits.clamp(0, MAX_FITS), limited_by, accepts_new_vms, checked_at)
        end

        record Fit, count : Int32, preset : Preset

        def self.fit(room : HostRoom, preset : Preset) : Fit?
          return Fit.new(room.fits, preset) if room.fits > 0
          presets.reverse_each do |smaller|
            next unless smaller.vcpus <= preset.vcpus && smaller.ram_mb <= preset.ram_mb && smaller.disk_gb <= preset.disk_gb
            next if smaller.key == preset.key
            count = fits_for(room, smaller)
            return Fit.new(count, smaller) if count > 0
          end
          nil
        end

        def self.presets : Array(Preset)
          VMPresenter::SIZE_PRESETS.map { |entry| preset(entry[0]) }
        end

        def self.fits_for(room : HostRoom, preset : Preset) : Int32
          [
            headroom(room.vcpus, preset.vcpus.to_i64),
            headroom(room.ram_mb, preset.ram_mb),
            headroom(room.disk_bytes, preset.disk_gb * GIB),
            room.free_ipv4,
          ].min.clamp(0, MAX_FITS)
        end

        def self.cpu_line(measure : Measure) : String
          "#{measure.given} of #{measure.limit} vCPUs given"
        end

        def self.ram_line(measure : Measure) : String
          "#{Web.bytes_pair(measure.given * MB, measure.limit * MB)} given"
        end

        def self.disk_line(measure : Measure) : String
          return "#{Web.bytes(measure.free)} free" if measure.nearly_full?
          "#{Web.bytes_pair(measure.given, measure.limit)} given"
        end

        def self.ratios_text : String
          "CPU at #{number(Settings.float("capacity.vcpu_ratio"))}:1, memory at #{number(Settings.float("capacity.ram_overcommit"))}x with #{Settings.int("capacity.ram_reserve_mb") // 1024} GB kept for the host, " \
          "disk at #{number(Settings.float("capacity.disk_overcommit"))}x with #{Settings.int("capacity.disk_min_free_percent")}% kept free"
        end

        private def self.headroom(measure : Measure, size : Int64) : Int32
          return MAX_FITS if size <= 0
          left = measure.limit - measure.given
          return 0 if left < size
          (left // size).clamp(0_i64, MAX_FITS.to_i64).to_i32
        end

        private def self.number(value : Float64) : String
          value == value.round ? value.to_i.to_s : value.round(2).to_s
        end
      end
    end
  end
end
