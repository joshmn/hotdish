require "../commands/change_config"
require "../commands/restart"
require "../commands/set_dns"
require "../dns_recovery"
require "../guest_watchdog_setup"
require "../numa_placement"
require "../queries/config"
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
        Queries::Config.new.config(vm)
      end

      def self.change_config(vm : VM, cpu_mode : String?, watchdog : Bool?, autostart : Bool?, actor : Audit::Actor, return_memory : Bool? = nil, numa_node : String? = nil, numa_strict : Bool? = nil) : ConfigResult
        Commands::ChangeConfig.new(vm, cpu_mode, watchdog, autostart, actor, return_memory, numa_node, numa_strict).call
      end

      def self.numa_change(host : Host, vm : VM, before : HostTypes::VmConfig, node_text : String?, strict : Bool?) : HostTypes::NumaPin?
        NumaPlacement.new.numa_change(host, vm, before, node_text, strict)
      end

      def self.set_dns(vm : VM, entries : Array(String), actor : Audit::Actor) : Int64
        Commands::SetDns.new(vm, entries, actor).call
      end

      def self.settle_dns(vm : VM, job : Jobs::Job, reporter : Jobs::Reporter) : Nil
        DnsRecovery.new.settle_dns(vm, job, reporter)
      end

      def self.restart(vm : VM, actor : Audit::Actor, reason : String = "pending changes", extra : Hash(String, String) = {} of String => String) : Int64
        Commands::Restart.new(vm, actor, reason, extra).call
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
