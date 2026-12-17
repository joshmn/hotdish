module Hotdish
  module VMs
    module Commands
      class RemovePassword
        def initialize(@vm : VM, @actor : Audit::Actor)
        end

        def call : Nil
          vm = @vm
          Service.guarded(vm, @actor, "vm.remove_password") do |current|
            GuestPassword.new.apply_password(current, nil)
            Passwords.record(current.id, "removed")
          end
        end
      end
    end
  end
end
