module Hotdish
  module VMs
    module Commands
      class InstallIntegration
        def initialize(@vm : VM, @id : String, @actor : Audit::Actor)
        end

        def call : Int64
          vm = @vm
          integration = GuestIntegrations.find!(@id)
          details = {"integration" => integration.id, "version" => integration.version}
          Service.guarded(vm, @actor, "vm.integration_install", details) do |current|
            if reason = integration.unsupported_reason(current)
              raise ValidationError.new(reason)
            end
            raise ValidationError.new("#{integration.title} isn't configured yet. Set it up under Settings, Integrations, #{integration.title} first") unless integration.configured?
            host = Service.host_for(current)
            IntegrationJob.new.ensure_integration_running!(host, current)
            host_name = Hosts.get?(current.host_id).try(&.name) || "unknown"
            files = integration.staged_files(current, host_name)
            secrets = integration.secrets
            fingerprint = integration.fingerprint
            Service.enqueue_claimed("vm.integration_install", host, current.id, current.name, @actor, details) do |reporter|
              IntegrationJob.new.audit_integration("vm.integration_installed", @actor, current.name, details) do
                IntegrationJob.new.run_integration(host, current, integration, integration.install_script, files, secrets, reporter, "installing")
                GuestIntegrations.mark_installed(current.id, integration, fingerprint)
              end
            end
          end
        end
      end
    end
  end
end
