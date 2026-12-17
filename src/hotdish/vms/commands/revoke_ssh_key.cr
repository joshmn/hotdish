module Hotdish
  module VMs
    module Commands
      class RevokeSshKey
        def initialize(@vm : VM, @key_id : Int64, @actor : Audit::Actor)
        end

        def call : Nil
          vm = @vm
          key = SSHKeys.find?(@key_id) || raise ValidationError.new("that SSH key doesn't exist")
          Service.guarded(vm, @actor, "vm.revoke_ssh_key", {"key" => key.name, "fingerprint" => key.fingerprint}) do |current|
            result = GuestAccess.new.guest_script(current, GuestScripts::SSHKeys::REVOKE, [GuestAccess.new.guest_user(current), GuestAccess.new.key_blob(key.public_key)])
            raise Error.new("couldn't remove the key from #{current.name}: #{result.stderr.strip.presence || "exit #{result.exit_code}"}") unless result.success?
          end
        end
      end
    end
  end
end
