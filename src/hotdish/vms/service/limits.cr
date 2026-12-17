require "../commands/set_limits"
require "../service"
require "../limits"

module Hotdish
  module VMs
    module Service
      def self.limits(vm : VM) : HostTypes::VmLimits
        Limits.for(vm.id)
      end

      def self.set_limits(vm : VM, limits : HostTypes::VmLimits, actor : Audit::Actor) : HostTypes::VmLimits
        Commands::SetLimits.new(vm, limits, actor).call
      end
    end
  end
end
