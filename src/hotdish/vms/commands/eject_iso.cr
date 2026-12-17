module Hotdish
  module VMs
    module Commands
      class EjectIso
        def initialize(@vm : VM, @actor : Audit::Actor)
        end

        def call : Array(String)
          vm = @vm
          install = IsoInstallRepository.new.find?(vm.id) || raise ValidationError.new("#{vm.name} wasn't installed from an ISO, so there's nothing to eject")
          Service.guarded(vm, @actor, "vm.eject_iso", {"iso" => install.iso_name}) do |current|
            host = Service.host_for(current)
            ejected = host.eject_iso(current.name)
            Hotdish.db.writer.exec("UPDATE vm_iso_installs SET ejected_at = unixepoch() WHERE vm_id = ?", current.id)
            Repo.publish_state(current.id)
            ejected
          end
        end
      end
    end
  end
end
