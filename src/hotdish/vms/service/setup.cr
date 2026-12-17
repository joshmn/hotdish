require "../commands/enable_features"
require "../queries/features"
require "../service"

module Hotdish
  module VMs
    module Service
      def self.features(vm : VM) : HostTypes::VmFeatures
        Queries::Features.new.features(vm)
      end

      def self.enable_features(vm : VM, actor : Audit::Actor) : HostTypes::VmFeatures
        Commands::EnableFeatures.new(vm, actor).call
      end
    end
  end
end
