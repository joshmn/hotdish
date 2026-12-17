module Hotdish
  module VMs
    module Queries
      class Features
        def features(vm : VM) : HostTypes::VmFeatures
          Service.host_for(vm).vm_features(vm.name)
        rescue error : Host::Error
          raise Error.new(error.message || "couldn't read #{vm.name}'s settings from the host")
        end
      end
    end
  end
end
