require "./condition"
require "./observed_hosts"
require "./vm_subjects"
require "./quiet_hosts"
require "./conditions/*"

module Hotdish
  module Monitoring
    module Conditions
      PERCENT_BAND = 2.0

      private REGISTRY = {
        "host_disk"          => HostDisk.new,
        "vm_disk"            => VmDisk.new,
        "host_ram"           => HostRam.new,
        "smart_failure"      => SmartFailure.new,
        "vm_stopped"         => VmStopped.new,
        "agent_unresponsive" => AgentUnresponsive.new,
        "check_failing"      => CheckFailing.new,
        "ip_pool_low"        => IpPoolLow.new,
        "libvirtd_down"      => LibvirtdDown.new,
        "mdraid_degraded"    => MdraidDegraded.new,
        "host_offline"       => HostOffline.new,
        "vm_crashed"         => VmCrashed.new,
      } of String => Condition

      def self.find?(key : String) : Condition?
        REGISTRY[key]?
      end
    end
  end
end
