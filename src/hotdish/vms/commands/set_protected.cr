module Hotdish
  module VMs
    module Commands
      class SetProtected
        def initialize(@vm : VM, @on : Bool, @typed_name : String?, @actor : Audit::Actor)
        end

        def call : Nil
          typed_name = @typed_name
          vm = @vm
          Service.guarded(vm, @actor, @on ? "vm.protect" : "vm.unprotect", ready: false) do |current|
            if !@on && typed_name != current.name
              raise ValidationError.new("type #{current.name} to turn protection off")
            end
            Hotdish.db.writer.exec("UPDATE vms SET protected = ?, updated_at = unixepoch() WHERE id = ?", @on ? 1 : 0, current.id)
            Repo.publish_state(current.id)
          end
        end
      end
    end
  end
end
