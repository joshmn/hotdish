require "../service"

module Hotdish
  module VMs
    module Service
      def self.features(vm : VM) : HostTypes::VmFeatures
        host_for(vm).vm_features(vm.name)
      rescue error : Host::Error
        raise Error.new(error.message || "couldn't read #{vm.name}'s settings from the host")
      end

      def self.enable_features(vm : VM, actor : Audit::Actor) : HostTypes::VmFeatures
        guarded(vm, actor, "vm.features") do |current|
          features = host_for(current).enable_vm_features(current.name)
          Pending.refresh(current)
          features
        end
      end
    end
  end
end
