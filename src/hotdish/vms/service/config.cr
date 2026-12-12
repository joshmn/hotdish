require "../service"
require "../guest_network"
require "../pending"
require "../vm_dns"
require "../guest_os"
require "../../guest_watchdog"
require "./resize"
require "./guest"

module Hotdish
  module VMs
    module Service
      WATCHDOG_DIRS    = "/etc/systemd/system.conf.d /usr/local/sbin /etc/systemd/system"
      WATCHDOG_CONFIG  = "/etc/systemd/system.conf.d/60-hotdish-watchdog.conf"
      WATCHDOG_SCRIPT  = "/usr/local/sbin/hotdish-watchdog"
      WATCHDOG_UNIT    = "/etc/systemd/system/hotdish-watchdog.service"
      WATCHDOG_ENABLE  = "systemctl daemon-reload && systemctl enable hotdish-watchdog.service"
      WATCHDOG_DISABLE = "systemctl disable hotdish-watchdog.service >/dev/null 2>&1; rm -f #{WATCHDOG_CONFIG} #{WATCHDOG_SCRIPT} #{WATCHDOG_UNIT}; systemctl daemon-reload"

      record ConfigResult, config : HostTypes::VmConfig, pending : Pending::State, notes : Array(String)

      def self.config(vm : VM) : HostTypes::VmConfig
        host_for(vm).vm_config(vm.name)
      rescue error : Host::Error
        raise Error.new(error.message || "couldn't read #{vm.name}'s settings from the host")
      end

      def self.change_config(vm : VM, cpu_mode : String?, watchdog : Bool?, autostart : Bool?, actor : Audit::Actor, return_memory : Bool? = nil) : ConfigResult
        details = {} of String => String
        cpu_mode.try { |value| details["cpu_mode"] = value }
        watchdog.try { |value| details["watchdog"] = value.to_s }
        autostart.try { |value| details["autostart"] = value.to_s }
        return_memory.try { |value| details["return_memory"] = value.to_s }
        guarded(vm, actor, "vm.config", details) do |current|
          apply_config(current, cpu_mode, watchdog, autostart, return_memory)
        end
      end

      private def self.apply_config(current : VM, cpu_mode : String?, watchdog : Bool?, autostart : Bool?, return_memory : Bool?) : ConfigResult
        if cpu_mode && !HostTypes::CPU_MODES.includes?(cpu_mode)
          raise ValidationError.new("the CPU model must be #{HostTypes::CPU_MODES.join(" or ")}")
        end
        host = host_for(current)
        before = host.vm_config(current.name)
        cpu_mode = nil if cpu_mode == before.saved.cpu_mode
        watchdog = nil if watchdog == before.saved.watchdog
        autostart = nil if autostart == before.autostart
        return_memory = nil if return_memory == before.saved.return_memory
        raise ValidationError.new("#{current.name} already has those settings, so there's nothing to change") unless cpu_mode || !watchdog.nil? || !autostart.nil? || !return_memory.nil?
        raise ValidationError.new("#{host.name} has no KVM, so the CPU model can't be changed on its VMs. They always get QEMU's max CPU") if cpu_mode && !before.kvm
        notes = [] of String
        watchdog.try { |on| notes.concat(set_up_watchdog(host, current, on, before.running != nil)) }
        after = host.change_vm_config(current.name, HostTypes::VmConfigChange.new(cpu_mode: cpu_mode, watchdog: watchdog, autostart: autostart, return_memory: return_memory))
        autostart.try { |on| Hotdish.db.writer.exec("UPDATE vms SET autostart = ?, updated_at = unixepoch() WHERE id = ?", on ? 1 : 0, current.id) }
        ConfigResult.new(after, Pending.record(current, after), notes)
      end

      private def self.set_up_watchdog(host : Host, vm : VM, on : Bool, running : Bool) : Array(String)
        if GuestOs.iso?(vm) || GuestOs.profile_for(vm).nil?
          raise ValidationError.new("Hot Dish can only set up the watchdog in VMs it made from a cloud image, and #{vm.name} wasn't")
        end
        agent = running && host.agent_ping(vm.name)
        if on
          raise Error.new("Hot Dish sets up the watchdog from inside the VM, so #{vm.name} has to be running with its guest agent answering. Start it and try again") unless agent
          guest_shell(host, vm, "mkdir -p #{WATCHDOG_DIRS}", "create the watchdog folders")
          host.write_file(vm.name, WATCHDOG_CONFIG, GuestWatchdog::CONFIG, 0o644)
          host.write_file(vm.name, WATCHDOG_SCRIPT, GuestWatchdog::SCRIPT, 0o755)
          host.write_file(vm.name, WATCHDOG_UNIT, GuestWatchdog::UNIT, 0o644)
          guest_shell(host, vm, WATCHDOG_ENABLE, "turn on the watchdog service")
          return [] of String
        end
        unless agent
          return ["#{vm.name}'s guest agent didn't answer, so the watchdog settings in the VM were left alone. They do nothing without the watchdog device"]
        end
        guest_shell(host, vm, WATCHDOG_DISABLE, "remove the watchdog settings")
        [] of String
      end

      private def self.guest_shell(host : Host, vm : VM, script : String, what : String) : Nil
        result = host.exec(vm.name, ["/bin/sh", "-c", script], timeout: 60.seconds)
        return if result.success?
        detail = result.timed_out ? "timed out" : (result.stderr.strip.presence || "exit #{result.exit_code}")
        raise Error.new("couldn't #{what} inside #{vm.name}: #{detail}")
      end

      def self.set_dns(vm : VM, entries : Array(String), actor : Audit::Actor) : Int64
        list = VmDns.parse(entries)
        wanted = list.empty? ? nil : list
        details = {"dns" => wanted.try(&.join(",")) || "address range"}
        guarded(vm, actor, "vm.dns", details) do |current|
          raise ValidationError.new("#{current.name} already uses those DNS servers, so there's nothing to change") if wanted == VmDns.for(current.id)
          GuestNetwork.require!(current, "change its DNS servers")
          profile = GuestOs.require!(current, "change its DNS servers")
          host = host_for(current)
          unless host.domain(current.name).try(&.state.up?)
            raise Error.new("#{current.name} isn't running. Hot Dish writes DNS servers into the VM through its guest agent, so start it first")
          end
          addresses = IpPool.addresses_for(current.id)
          raise Error.new("#{current.name} has no addresses in the IP pool, so Hot Dish has no network settings to write for it") if addresses.empty?
          enqueue_claimed("vm.dns", host, current.id, current.name, actor, details) do |reporter|
            run_set_dns(host, current, profile, addresses, wanted, actor, reporter)
          end
        end
      end

      private def self.run_set_dns(host : Host, vm : VM, profile : OsProfiles::Profile, addresses : Array(IpPool::Address), wanted : Array(String)?, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
        servers = VmDns.effective(addresses, wanted)
        begin
          reporter.phase("writing the network config")
          GuestOs.write_main(host, vm, profile, addresses, wanted)
          reporter.phase("applying the network config")
          apply_network(host, vm, reporter)
          Hotdish.db.writer.exec("UPDATE vms SET dns = ?, updated_at = unixepoch() WHERE id = ?", wanted.try(&.join(",")), vm.id)
          reporter.log(wanted ? "#{vm.name} now uses #{servers.join(", ")} for DNS" : "#{vm.name} is back on its address range's DNS servers: #{servers.join(", ")}")
          Repo.publish_state(vm.id)
        rescue error
          restore_network(host, vm, addresses, reporter)
          Audit.record("vm.dns", actor, vm.name, {"error" => error.message.to_s}, Audit::Result::Failed)
          raise error
        end
      end

      def self.restart(vm : VM, actor : Audit::Actor, reason : String = "pending changes", extra : Hash(String, String) = {} of String => String) : Int64
        guarded(vm, actor, "vm.restart_requested", {"reason" => reason}.merge(extra)) do |current|
          enqueue_restart(host_for(current), current, actor, reason, extra)
        end
      end

      def self.reapply_autostart(host : Host, vm_id : Int64, reporter : Jobs::Reporter) : Nil
        row = Hotdish.db.reader.query_one?("SELECT name, autostart FROM vms WHERE id = ?", vm_id, as: {String, Int64})
        return unless row
        name, autostart = row
        return unless autostart == 0
        host.change_vm_config(name, HostTypes::VmConfigChange.new(autostart: false))
        reporter.log("#{name} still won't start when #{host.name} boots")
      rescue error : Host::Error
        reporter.log("couldn't turn off Start with the host for #{row.try(&.[0])} on #{host.name}: #{error.message}. Change it again on its Settings tab")
      end
    end
  end
end
