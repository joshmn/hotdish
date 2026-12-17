module Hotdish
  module VMs
    module Commands
      class PushSshKey
        def initialize(@vm : VM, @key_id : Int64, @actor : Audit::Actor)
        end

        def call : Nil
          vm = @vm
          key = SSHKeys.find?(@key_id) || raise ValidationError.new("that SSH key doesn't exist")
          Service.guarded(vm, @actor, "vm.push_ssh_key", {"key" => key.name, "fingerprint" => key.fingerprint}) do |current|
            result = GuestAccess.new.guest_script(current, GuestScripts::SSHKeys::AUTHORIZE, [GuestAccess.new.guest_user(current), key.public_key, GuestAccess.new.key_blob(key.public_key)])
            raise Error.new("couldn't add the key to #{current.name}: #{result.stderr.strip.presence || "exit #{result.exit_code}"}") unless result.success?
          end
        end
      end
    end
  end
end
