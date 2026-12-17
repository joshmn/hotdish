module Hotdish
  module PrivateNetworks
    class JoinRequirements
      def check_joinable!(host : Host, network : Network, vm : VMs::VM) : Nil
        if vm.host_id != network.host_id
          raise RefusedError.new("#{vm.name} is on #{host_name_for(vm.host_id)}, but this network is on #{host_name_for(network.host_id)}. A private network only reaches VMs on the same host. To connect VMs across hosts, use Tailscale")
        end
        raise RefusedError.new("#{vm.name} is already on #{network.name}") if Repo.member?(network.id, vm.id)
        raise RefusedError.new("#{vm.name} isn't ready yet. Wait for it to finish setting up") unless vm.ready?
        raise RefusedError.new("#{vm.name} is moving to another host. Wait for the move to finish") if VMs::Moving.active?(vm.id)
        raise RefusedError.new(VMs::GuestOs.refusal(vm, "set up a private network inside it") + ".") unless VMs::GuestOs.profile_for(vm)
        running = host.domain(vm.name).try(&.state.up?) || false
        raise RefusedError.new("start #{vm.name} first. Hot Dish sets up the private address from inside the VM, so it has to be running") unless running
        raise RefusedError.new("#{vm.name} is running but its guest agent isn't answering. Give it a minute and try again") unless host.agent_ping(vm.name)
      end

      def host_name_for(host_id : Int64) : String
        Hosts::Repo.name?(host_id) || raise NotFoundError.new("that host doesn't exist")
      end
    end
  end
end
