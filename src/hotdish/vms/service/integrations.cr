require "../commands/install_integration"
require "../commands/remove_integration"
require "../integration_job"
require "../service"
require "../../guest_integrations"

module Hotdish
  module VMs
    module Service
      INTEGRATION_LOG_LINES = 400

      class_property integration_seconds : Int32 = 570
      class_property integration_exec_cap : Time::Span = 10.minutes

      def self.install_integration(vm : VM, id : String, actor : Audit::Actor) : Int64
        Commands::InstallIntegration.new(vm, id, actor).call
      end

      def self.remove_integration(vm : VM, id : String, actor : Audit::Actor) : Int64
        Commands::RemoveIntegration.new(vm, id, actor).call
      end
    end
  end
end
