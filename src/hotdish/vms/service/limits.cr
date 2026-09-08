require "../service"
require "../limits"

module Hotdish
  module VMs
    module Service
      def self.limits(vm : VM) : HostTypes::VmLimits
        Limits.for(vm.id)
      end

      def self.set_limits(vm : VM, limits : HostTypes::VmLimits, actor : Audit::Actor) : HostTypes::VmLimits
        Limits.validate!(limits)
        details = Limits.to_hash(limits).transform_values(&.to_s)
        guarded(vm, actor, "vm.limits", details) do |current|
          host = host_for(current)
          Limits.check_shaping!(host, limits)
          host.set_vm_limits(current.name, current.mac, limits)
          Limits.save(current.id, limits)
          Repo.publish_state(current.id)
          limits
        end
      end
    end
  end
end
