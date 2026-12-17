module Hotdish
  module VMs
    class GuestPassword
      def apply_password(vm : VM, password_hash : String?) : Nil
        host = Service.host_for(vm)
        info = host.domain(vm.name) || raise Error.new("#{vm.name} isn't on #{host.name} anymore")
        raise Error.new("#{vm.name} isn't running. Start it and try again") unless info.state.up?
        begin
          host.set_user_password(vm.name, GuestAccess.new.guest_user(vm), password_hash)
        rescue error : Host::AgentUnavailable
          raise AgentDeadError.new("the guest agent on #{vm.name} isn't answering. If #{vm.name} just started, give it a minute and try again")
        end
      end
    end
  end
end
