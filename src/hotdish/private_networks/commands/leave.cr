module Hotdish
  module PrivateNetworks
    module Commands
      class Leave
        def initialize(@network : Network, @vm : VMs::VM, @actor : Audit::Actor)
        end

        def call : Int64
          network = @network
          raise NotFoundError.new("#{@vm.name} isn't on #{network.name}") unless Repo.member?(network.id, @vm.id)
          params = {"network" => network.name, "network_id" => network.id.to_s}
          Jobs.enqueue("private_network.leave", host_id: network.host_id, actor: @actor, vm_id: @vm.id, vm_name: @vm.name, params: params, subject: Jobs::Subject.private_network(network.id, network.name)) do |reporter|
            perform_leave(network, @vm, @actor, reporter)
          end
        end

        private def perform_leave(network : Network, vm : VMs::VM, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
          details = {"id" => network.id.to_s, "vm" => vm.name}
          Audit.track("private_network.leave", actor, network.name, details) do
            member = Repo.member?(network.id, vm.id) || raise NotFoundError.new("#{vm.name} isn't on #{network.name}")
            host = Hosts.get(network.host_id)
            details["address"] = member.address
            reporter.phase("taking #{vm.name} off #{network.name}")
            GuestAccess.new.clean_guest(host, network, vm, reporter, apply: true)
            host.detach_private_nic(vm.name, member.mac)
            Repo.remove_member(network.id, vm.id)
            reporter.log("#{vm.name} is no longer on #{network.name}")
          end
        end
      end
    end
  end
end
