module Hotdish
  module VMs
    module Commands
      class ChangeConfig
        def initialize(@vm : VM, @cpu_mode : String?, @watchdog : Bool?, @autostart : Bool?, @actor : Audit::Actor, @return_memory : Bool? = nil, @numa_node : String? = nil, @numa_strict : Bool? = nil)
        end

        def call : Service::ConfigResult
          numa_strict = @numa_strict
          numa_node = @numa_node
          return_memory = @return_memory
          autostart = @autostart
          watchdog = @watchdog
          cpu_mode = @cpu_mode
          vm = @vm
          details = {} of String => String
          cpu_mode.try { |value| details["cpu_mode"] = value }
          watchdog.try { |value| details["watchdog"] = value.to_s }
          autostart.try { |value| details["autostart"] = value.to_s }
          return_memory.try { |value| details["return_memory"] = value.to_s }
          numa_node.presence.try { |value| details["numa_node"] = value }
          numa_strict.try { |value| details["numa_strict"] = value.to_s }
          Service.guarded(vm, @actor, "vm.config", details) do |current|
            apply_config(current, cpu_mode, watchdog, autostart, return_memory, numa_node, numa_strict)
          end
        end

        private def apply_config(current : VM, cpu_mode : String?, watchdog : Bool?, autostart : Bool?, return_memory : Bool?, numa_node : String? = nil, numa_strict : Bool? = nil) : Service::ConfigResult
          if cpu_mode && !HostTypes::CPU_MODES.includes?(cpu_mode)
            raise ValidationError.new("the CPU model must be #{HostTypes::CPU_MODES.join(" or ")}")
          end
          host = Service.host_for(current)
          before = host.vm_config(current.name)
          cpu_mode = nil if cpu_mode == before.saved.cpu_mode
          watchdog = nil if watchdog == before.saved.watchdog
          autostart = nil if autostart == before.autostart
          return_memory = nil if return_memory == before.saved.return_memory
          numa = NumaPlacement.new.numa_change(host, current, before, numa_node, numa_strict)
          raise ValidationError.new("#{current.name} already has those settings, so there's nothing to change") unless cpu_mode || !watchdog.nil? || !autostart.nil? || !return_memory.nil? || numa
          raise ValidationError.new("#{host.name} has no KVM, so the CPU model can't be changed on its VMs. They always get QEMU's max CPU") if cpu_mode && !before.kvm
          notes = [] of String
          watchdog.try { |on| notes.concat(GuestWatchdogSetup.new.set_up_watchdog(host, current, on, before.running != nil)) }
          after = host.change_vm_config(current.name, HostTypes::VmConfigChange.new(cpu_mode: cpu_mode, watchdog: watchdog, autostart: autostart, return_memory: return_memory, numa: numa))
          autostart.try { |on| Hotdish.db.writer.exec("UPDATE vms SET autostart = ?, updated_at = unixepoch() WHERE id = ?", on ? 1 : 0, current.id) }
          Service::ConfigResult.new(after, Pending.record(current, after), notes)
        end
      end
    end
  end
end
