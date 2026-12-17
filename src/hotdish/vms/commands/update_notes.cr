module Hotdish
  module VMs
    module Commands
      class UpdateNotes
        def initialize(@vm : VM, @notes : String, @actor : Audit::Actor)
        end

        def call : Nil
          notes = @notes
          vm = @vm
          raise ValidationError.new("notes can't be longer than #{Service::MAX_NOTES} characters") if notes.size > Service::MAX_NOTES
          Service.guarded(vm, @actor, "vm.notes", {"length" => notes.size.to_s}, ready: false) do |current|
            Hotdish.db.writer.exec("UPDATE vms SET notes = ?, updated_at = unixepoch() WHERE id = ?", notes, current.id)
          end
        end
      end
    end
  end
end
