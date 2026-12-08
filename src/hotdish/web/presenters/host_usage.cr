require "../../host/types"
require "./disk_use_presenter"

module Hotdish
  module Web
    record HostUsage,
      vms : Int32,
      running : Int32,
      vcpus_allocated : Int32,
      ram_allocated_bytes : Int64,
      vm_cores : Float64,
      vm_memory_host_bytes : Int64?,
      vm_memory_inside_bytes : Int64?,
      memory_unreported : Int32,
      vm_disk_read_bps : Int64,
      vm_disk_write_bps : Int64,
      vm_net_rx_bps : Int64,
      vm_net_tx_bps : Int64,
      disk : HostDiskTotals?,
      host : HostTypes::HostStats? do
      def host_cores : Float64?
        host.try { |stats| stats.cpu_percent * stats.cpu_count / 100.0 }
      end

      def other_cores : Float64?
        host_cores.try { |total| {total - vm_cores, 0.0}.max }
      end

      def host_memory_used_bytes : Int64?
        host.try(&.memory_used_kb.*(1024))
      end

      def other_memory_bytes : Int64?
        used = host_memory_used_bytes
        mine = vm_memory_host_bytes
        return nil unless used && mine && memory_unreported == 0
        {used - mine, 0_i64}.max
      end

      def host_disk_bps : Int64?
        host.try { |stats| stats.disk_read_bps + stats.disk_write_bps }
      end

      def vm_disk_bps : Int64
        vm_disk_read_bps + vm_disk_write_bps
      end

      def other_disk_bps : Int64?
        host_disk_bps.try { |total| {total - vm_disk_bps, 0_i64}.max }
      end

      def percent_of_host(part : Int | Float, whole : Int | Float | Nil) : Float64?
        return nil unless whole && whole > 0
        (part.to_f * 100.0 / whole.to_f).round(1)
      end
    end

    module HostUsagePresenter
      def self.build(vms : Array(HostVm), host : HostTypes::HostStats?, disk : HostDiskTotals?) : HostUsage
        live = vms.compact_map { |item| item.stats.try { |stats| stats if stats.state.up? } }
        reported = live.compact_map(&.memory_rss_kb)
        inside = live.compact_map(&.memory_used_kb)
        HostUsage.new(
          vms: vms.size,
          running: live.size,
          vcpus_allocated: vms.sum(&.vm.vcpus),
          ram_allocated_bytes: vms.sum(0_i64) { |item| item.vm.ram_mb.to_i64 * 1024 * 1024 },
          vm_cores: live.sum(0.0) { |stats| stats.cpu_percent * stats.vcpus / 100.0 }.round(2),
          vm_memory_host_bytes: reported.empty? && !live.empty? ? nil : reported.sum(0_i64) * 1024,
          vm_memory_inside_bytes: inside.empty? && !live.empty? ? nil : inside.sum(0_i64) * 1024,
          memory_unreported: live.size - reported.size,
          vm_disk_read_bps: live.sum(0_i64, &.disk_read_bps),
          vm_disk_write_bps: live.sum(0_i64, &.disk_write_bps),
          vm_net_rx_bps: live.sum(0_i64, &.net_rx_bps),
          vm_net_tx_bps: live.sum(0_i64, &.net_tx_bps),
          disk: disk,
          host: host
        )
      end
    end
  end
end
