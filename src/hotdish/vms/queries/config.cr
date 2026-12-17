module Hotdish
  module VMs
    module Queries
      class Config
        def config(vm : VM) : HostTypes::VmConfig
          Service.host_for(vm).vm_config(vm.name)
        rescue error : Host::Error
          raise Error.new(error.message || "couldn't read #{vm.name}'s settings from the host")
        end
      end
    end
  end
end
