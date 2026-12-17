module Hotdish
  module VMs
    module Commands
      class SetLimits
        def initialize(@vm : VM, @limits : HostTypes::VmLimits, @actor : Audit::Actor)
        end

        def call : HostTypes::VmLimits
          vm = @vm
          Limits.validate!(@limits)
          details = Limits.to_hash(@limits).transform_values(&.to_s)
          Service.guarded(vm, @actor, "vm.limits", details) do |current|
            host = Service.host_for(current)
            Limits.check_shaping!(host, @limits)
            host.set_vm_limits(current.name, current.mac, @limits)
            Limits.save(current.id, @limits)
            Repo.publish_state(current.id)
            @limits
          end
        end
      end
    end
  end
end
