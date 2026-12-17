module Hotdish
  module VMs
    class GuestAccess
      def guest_user(vm : VM) : String
        vm.username.presence || Images.find?(vm.image_id).try { |image| Images.username_for(image) } || Settings.string("vm.username")
      end

      def key_blob(public_key : String) : String
        public_key.split(' ')[1]? || public_key
      end

      def guest_script(vm : VM, script : String, args : Array(String)) : HostTypes::ExecResult
        Service.host_for(vm).exec(vm.name, ["/bin/bash", "-c", script, "hotdish"] + args, timeout: 30.seconds)
      end

      def ensure_agent!(host : Host, vm : VM, consequence : String) : Nil
        alive = begin
          host.agent_ping(vm.name)
        rescue Host::Error
          false
        end
        return if alive
        raise AgentDeadError.new("the guest agent on #{vm.name} isn't answering, so #{consequence}. Open the VNC console for #{vm.name}, change the network config by hand, then try again")
      end
    end
  end
end
