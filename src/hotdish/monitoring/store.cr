require "./ring_buffer"

module Hotdish
  module Monitoring
    class Store
      HOST_METRICS       = %w(cpu mem load1 disk_read disk_write net_rx net_tx)
      VM_METRICS         = %w(cpu mem disk_read disk_write net_rx net_tx)
      TEMPERATURE_PREFIX = "temp:"
      HOTTEST_PREFIX     = "temphot:"

      record Key, host_id : Int64, subject : String, metric : String
      record LatestHost, stats : HostTypes::HostStats, received_at : Int64
      record LatestVM, stats : HostTypes::DomainStats, host_id : Int64, received_at : Int64
      record VMState, up : Bool, since : Int64
      record AgentState, responsive : Bool, since : Int64
      record SmartCache, reports : Array(HostTypes::SmartReport)?, next_at : Int64, checked_at : Int64? = nil
      record GuestDisks, filesystems : Array(HostTypes::GuestFilesystem)?, at : Int64
      record HostDisk, bytes : Int64, at : Int64
      record LatestCapacity, capacity : HostTypes::Capacity, at : Int64

      @rings = {} of Key => RingBuffer
      @hosts = {} of Int64 => LatestHost
      @vms = {} of String => LatestVM
      @vm_states = {} of {Int64, String} => VMState
      @agents = {} of {Int64, String} => AgentState
      @smart = {} of Int64 => SmartCache
      @tailscale = {} of String => Bool
      @guest_disks = {} of {Int64, String} => GuestDisks
      @host_disks = {} of {Int64, String} => HostDisk
      @capacities = {} of Int64 => LatestCapacity
      @sampled = Set(Int64).new
      @mutex = Mutex.new

      def record_host(host_id : Int64, stats : HostTypes::HostStats, now : Int64) : Nil
        rx = stats.network.reject { |net| net.interface == "lo" }.sum(&.rx_bps)
        tx = stats.network.reject { |net| net.interface == "lo" }.sum(&.tx_bps)
        values = {
          "cpu"        => stats.cpu_percent,
          "mem"        => stats.memory_percent,
          "load1"      => stats.load1,
          "disk_read"  => stats.disk_read_bps.to_f,
          "disk_write" => stats.disk_write_bps.to_f,
          "net_rx"     => rx.to_f,
          "net_tx"     => tx.to_f,
        }
        Store.temperature_names(stats.temperatures).each_with_index do |name, index|
          values[name] = stats.temperatures[index].celsius
        end
        stats.temperatures.group_by { |sensor| Store.chip_of(sensor) }.each do |chip, sensors|
          values["#{HOTTEST_PREFIX}#{chip}"] = sensors.max_of(&.celsius)
        end
        @mutex.synchronize do
          @hosts[host_id] = LatestHost.new(stats, now)
          values.each { |metric, value| ring_for(host_id, "host", metric).push(now, value) if value.finite? }
        end
      end

      def record_domains(host_id : Int64, domains : Array(HostTypes::DomainStats), now : Int64) : Nil
        @mutex.synchronize do
          @sampled << host_id
          domains.each do |domain|
            subject = "vm:#{domain.name}"
            @vms[domain.name] = LatestVM.new(domain, host_id, now)
            values = {
              "cpu"        => domain.cpu_percent,
              "disk_read"  => domain.disk_read_bps.to_f,
              "disk_write" => domain.disk_write_bps.to_f,
              "net_rx"     => domain.net_rx_bps.to_f,
              "net_tx"     => domain.net_tx_bps.to_f,
            }
            values.each { |metric, value| ring_for(host_id, subject, metric).push(now, value) if value.finite? }
            used = domain.memory_used_kb
            if used && domain.memory_total_kb > 0
              ring_for(host_id, subject, "mem").push(now, (used * 100.0 / domain.memory_total_kb).round(1))
            end
          end
        end
      end

      def domains_sampled?(host_id : Int64) : Bool
        @mutex.synchronize { @sampled.includes?(host_id) }
      end

      def retain_vms(host_id : Int64, names : Set(String)) : Nil
        @mutex.synchronize do
          @vm_states.reject! { |(id, name), _| id == host_id && !names.includes?(name) }
          @agents.reject! { |(id, name), _| id == host_id && !names.includes?(name) }
          @guest_disks.reject! { |(id, name), _| id == host_id && !names.includes?(name) }
          @host_disks.reject! { |(id, name), _| id == host_id && !names.includes?(name) }
        end
      end

      def retain_tailscale(names : Set(String)) : Nil
        @mutex.synchronize { @tailscale.reject! { |name, _| !names.includes?(name) } }
      end

      def ring(host_id : Int64, subject : String, metric : String) : RingBuffer?
        @mutex.synchronize { @rings[Key.new(host_id, subject, metric)]? }
      end

      def self.chip_of(sensor : HostTypes::Temperature) : String
        sensor.chip.presence || sensor.label.partition(' ')[0]
      end

      def self.temperature_metric?(metric : String) : Bool
        (metric.starts_with?(TEMPERATURE_PREFIX) || metric.starts_with?(HOTTEST_PREFIX)) && metric.bytesize <= 120 && metric.each_char.all? { |char| char.ascii? && !char.control? }
      end

      def self.host_metric?(metric : String) : Bool
        HOST_METRICS.includes?(metric) || temperature_metric?(metric)
      end

      def self.temperature_names(sensors : Array(HostTypes::Temperature)) : Array(String)
        seen = Hash(String, Int32).new(0)
        sensors.map do |sensor|
          base = "#{TEMPERATURE_PREFIX}#{sensor.label}"
          seen[base] += 1
          seen[base] == 1 ? base : "#{base} #{seen[base]}"
        end
      end

      def temperature_metrics(host_id : Int64) : Array(String)
        @mutex.synchronize do
          @rings.keys.select { |key| key.host_id == host_id && key.subject == "host" && Store.temperature_metric?(key.metric) }.map(&.metric)
        end
      end

      def keys : Array(Key)
        @mutex.synchronize { @rings.keys }
      end

      def window(host_id : Int64, subject : String, metric : String, from : Int64, to : Int64 = Int64::MAX) : Array({Int64, Float64})
        ring(host_id, subject, metric).try(&.window(from, to)) || [] of {Int64, Float64}
      end

      def latest_host(host_id : Int64) : LatestHost?
        @mutex.synchronize { @hosts[host_id]? }
      end

      def latest_vm(name : String) : LatestVM?
        @mutex.synchronize { @vms[name]? }
      end

      def observe_vm(host_id : Int64, name : String, up : Bool, now : Int64) : Bool
        @mutex.synchronize do
          current = @vm_states[{host_id, name}]?
          @vm_states[{host_id, name}] = VMState.new(up, now) if current.nil? || current.up != up
          !current.nil? && current.up != up
        end
      end

      def store_capacity(host_id : Int64, capacity : HostTypes::Capacity, now : Int64) : Nil
        used = (capacity.disk_total_bytes - capacity.disk_free_bytes).to_f
        @mutex.synchronize do
          @capacities[host_id] = LatestCapacity.new(capacity, now)
          ring_for(host_id, "host", "storage_used").push(now, used) if capacity.disk_total_bytes > 0 && used >= 0
        end
      end

      def capacity(host_id : Int64) : LatestCapacity?
        @mutex.synchronize { @capacities[host_id]? }
      end

      def vm_state(host_id : Int64, name : String) : VMState?
        @mutex.synchronize { @vm_states[{host_id, name}]? }
      end

      def vm_up?(host_id : Int64, name : String) : Bool
        vm_state(host_id, name).try(&.up) || false
      end

      def vm_down_since(host_id : Int64, name : String) : Int64?
        state = vm_state(host_id, name)
        state && !state.up ? state.since : nil
      end

      def observe_agent(host_id : Int64, name : String, responsive : Bool, now : Int64) : Nil
        @mutex.synchronize do
          current = @agents[{host_id, name}]?
          @agents[{host_id, name}] = AgentState.new(responsive, now) if current.nil? || current.responsive != responsive
        end
      end

      def clear_agent(host_id : Int64, name : String) : Nil
        @mutex.synchronize { @agents.delete({host_id, name}) }
      end

      def agent_state(host_id : Int64, name : String) : AgentState?
        @mutex.synchronize { @agents[{host_id, name}]? }
      end

      def agent_bad_since(host_id : Int64, name : String) : Int64?
        state = agent_state(host_id, name)
        state && !state.responsive ? state.since : nil
      end

      def store_guest_disks(host_id : Int64, name : String, filesystems : Array(HostTypes::GuestFilesystem)?, now : Int64) : Nil
        @mutex.synchronize { @guest_disks[{host_id, name}] = GuestDisks.new(filesystems, now) }
      end

      def guest_disks(host_id : Int64, name : String) : GuestDisks?
        @mutex.synchronize { @guest_disks[{host_id, name}]? }
      end

      def guest_disks_for(host_id : Int64) : Hash(String, GuestDisks)
        @mutex.synchronize do
          @guest_disks.each_with_object({} of String => GuestDisks) { |((id, name), disks), found| found[name] = disks if id == host_id }
        end
      end

      def store_host_disks(host_id : Int64, usages : Array(HostTypes::VmDiskUsage), now : Int64) : Nil
        @mutex.synchronize do
          @host_disks.reject! { |(id, _), _| id == host_id }
          usages.each { |usage| @host_disks[{host_id, usage.name}] = HostDisk.new(usage.host_bytes, now) }
        end
      end

      def host_disk(host_id : Int64, name : String) : HostDisk?
        @mutex.synchronize { @host_disks[{host_id, name}]? }
      end

      def smart(host_id : Int64) : SmartCache?
        @mutex.synchronize { @smart[host_id]? }
      end

      def store_smart(host_id : Int64, cache : SmartCache) : Nil
        @mutex.synchronize { @smart[host_id] = cache }
      end

      def set_tailscale(name : String, online : Bool) : Nil
        @mutex.synchronize { @tailscale[name] = online }
      end

      def tailscale(name : String) : Bool?
        @mutex.synchronize { @tailscale[name]? }
      end

      def prune_stale(now : Int64, older_than : Int64 = 3600_i64) : Int32
        removed = 0
        @mutex.synchronize do
          @rings.reject! do |_, ring|
            newest = ring.last
            stale = newest.nil? || newest[0] < now - older_than
            removed += 1 if stale
            stale
          end
          @vms.reject! { |_, latest| latest.received_at < now - older_than }
          @guest_disks.reject! { |_, disks| disks.at < now - older_than }
          @host_disks.reject! { |_, disk| disk.at < now - older_than }
        end
        removed
      end

      def forget_host(host_id : Int64) : Nil
        @mutex.synchronize do
          @hosts.delete(host_id)
          @smart.delete(host_id)
          @capacities.delete(host_id)
          @sampled.delete(host_id)
          @rings.reject! { |key, _| key.host_id == host_id }
          @vms.reject! { |_, vm| vm.host_id == host_id }
        end
        retain_vms(host_id, Set(String).new)
      end

      def clear : Nil
        @mutex.synchronize do
          @rings.clear
          @hosts.clear
          @vms.clear
          @vm_states.clear
          @agents.clear
          @smart.clear
          @tailscale.clear
          @guest_disks.clear
          @host_disks.clear
          @capacities.clear
          @sampled.clear
        end
      end

      private def ring_for(host_id : Int64, subject : String, metric : String) : RingBuffer
        @rings[Key.new(host_id, subject, metric)] ||= RingBuffer.new
      end
    end
  end
end
