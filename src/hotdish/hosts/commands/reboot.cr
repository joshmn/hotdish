require "../host_updates"

module Hotdish
  module Hosts
    module Commands
      class Reboot
        def initialize(@host : Host, @actor : Audit::Actor)
        end

        def call : Nil
          vms = HostUpdates.new.restarting(VMs::Repo.for_host(@host.id))
          Audit.record("host.reboot", @actor, target: @host.name, details: {vms: vms})
          begin
            @host.reboot_host
          rescue error : Host::Error
            Audit.record("host.reboot", @actor, target: @host.name, details: {error: error.message.to_s}, result: Audit::Result::Failed)
            raise error
          end
        end
      end
    end
  end
end
