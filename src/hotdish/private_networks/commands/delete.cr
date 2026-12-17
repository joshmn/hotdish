module Hotdish
  module PrivateNetworks
    module Commands
      class Delete
        def initialize(@network : Network, @actor : Audit::Actor)
        end

        def call : Int64
          network = @network
          Repo.find!(network.id)
          params = {"network" => network.name, "network_id" => network.id.to_s}
          Jobs.enqueue("private_network.delete", host_id: network.host_id, actor: @actor, params: params, subject: Jobs::Subject.private_network(network.id, network.name)) do |reporter|
            perform_delete(network, @actor, reporter)
          end
        end

        private def perform_delete(network : Network, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
          details = {"id" => network.id.to_s}
          Audit.track("private_network.delete", actor, network.name, details) do
            host = Hosts.get(network.host_id)
            stuck = [] of String
            Repo.members(network.id).each do |member|
              reporter.check_cancelled!
              vm = VMs::Repo.find?(member.vm_id)
              unless vm
                Repo.remove_member(network.id, member.vm_id)
                next
              end
              Jobs.with_vm_lock(host.id, vm.name) do
                reporter.phase("taking #{vm.name} off #{network.name}")
                begin
                  GuestAccess.new.clean_guest(host, network, vm, reporter, apply: false)
                  host.detach_private_nic(vm.name, member.mac)
                  Repo.remove_member(network.id, vm.id)
                rescue error
                  reporter.log("couldn't take #{vm.name} off: #{error.message}")
                  stuck << vm.name
                end
              end
            end
            raise Error.new("couldn't take #{stuck.join(", ")} off #{network.name}, so the network was kept. Try again once they're reachable.") unless stuck.empty?
            reporter.phase("removing #{network.name}")
            host.remove_private_network(network.key)
            Repo.delete(network.id)
          end
        end
      end
    end
  end
end
