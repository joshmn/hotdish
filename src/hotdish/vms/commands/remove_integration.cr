module Hotdish
  module VMs
    module Commands
      class RemoveIntegration
        def initialize(@vm : VM, @id : String, @actor : Audit::Actor)
        end

        def call : Int64
          vm = @vm
          integration = GuestIntegrations.find!(@id)
          details = {"integration" => integration.id}
          Service.guarded(vm, @actor, "vm.integration_remove", details) do |current|
            host = Service.host_for(current)
            IntegrationJob.new.ensure_integration_running!(host, current)
            Service.enqueue_claimed("vm.integration_remove", host, current.id, current.name, @actor, details) do |reporter|
              IntegrationJob.new.audit_integration("vm.integration_removed", @actor, current.name, details) do
                IntegrationJob.new.run_integration(host, current, integration, integration.remove_script, [] of GuestIntegrations::StagedFile, [] of String, reporter, "removing")
                GuestIntegrations.forget(current.id, integration.id)
              end
            end
          end
        end
      end
    end
  end
end
