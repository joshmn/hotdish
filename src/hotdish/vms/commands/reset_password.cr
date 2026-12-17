module Hotdish
  module VMs
    module Commands
      class ResetPassword
        def initialize(@vm : VM, @password : String?, @password_hash : String?, @actor : Audit::Actor, @generated : Bool = false)
        end

        def call : Nil
          generated = @generated
          password_hash = @password_hash
          password = @password
          vm = @vm
          hash = Passwords.hash_from(password, password_hash) || raise ValidationError.new("type a password")
          how = generated ? "generated" : (password ? "typed" : "hash")
          Service.guarded(vm, @actor, "vm.reset_password", {"how" => how}) do |current|
            GuestPassword.new.apply_password(current, hash)
            Passwords.record(current.id, "set")
          end
        end
      end
    end
  end
end
