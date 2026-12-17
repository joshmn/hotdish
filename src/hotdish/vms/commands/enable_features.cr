module Hotdish
  module VMs
    module Commands
      class EnableFeatures
        def initialize(@vm : VM, @actor : Audit::Actor)
        end

        def call : HostTypes::VmFeatures
          vm = @vm
          Service.guarded(vm, @actor, "vm.features") do |current|
            features = Service.host_for(current).enable_vm_features(current.name)
            Pending.refresh(current)
            features
          end
        end
      end
    end
  end
end
