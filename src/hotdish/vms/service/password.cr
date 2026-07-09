require "../service"
require "../passwords"
require "./guest"

module Hotdish
  module VMs
    module Service
      def self.reset_password(vm : VM, password : String?, password_hash : String?, actor : Audit::Actor, generated : Bool = false) : Nil
        hash = Passwords.hash_from(password, password_hash) || raise ValidationError.new("type a password")
        how = generated ? "generated" : (password ? "typed" : "hash")
        guarded(vm, actor, "vm.reset_password", {"how" => how}) do |current|
          apply_password(current, hash)
          Passwords.record(current.id, "set")
        end
      end

      def self.remove_password(vm : VM, actor : Audit::Actor) : Nil
        guarded(vm, actor, "vm.remove_password") do |current|
          apply_password(current, nil)
          Passwords.record(current.id, "removed")
        end
      end

      private def self.apply_password(vm : VM, password_hash : String?) : Nil
        host = host_for(vm)
        info = host.domain(vm.name) || raise Error.new("#{vm.name} isn't on #{host.name} anymore")
        raise Error.new("#{vm.name} isn't running. Start it and try again") unless info.state.up?
        begin
          host.set_user_password(vm.name, guest_user(vm), password_hash)
        rescue error : Host::AgentUnavailable
          raise AgentDeadError.new("the guest agent on #{vm.name} isn't answering. If #{vm.name} just started, give it a minute and try again")
        end
      end
    end
  end
end
