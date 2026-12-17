module Hotdish
  module PrivateNetworks
    module Commands
      class Join
        def initialize(@network : Network, @vm : VMs::VM, @actor : Audit::Actor)
        end

        def call : Int64
          network = @network
          network = Repo.find!(network.id)
          host = Hosts.get(network.host_id)
          JoinRequirements.new.check_joinable!(host, network, @vm)
          params = {"network" => network.name, "network_id" => network.id.to_s}
          Jobs.enqueue("private_network.join", host_id: network.host_id, actor: @actor, vm_id: @vm.id, vm_name: @vm.name, params: params, subject: Jobs::Subject.private_network(network.id, network.name)) do |reporter|
            perform_join(network, @vm, @actor, reporter)
          end
        end

        private def perform_join(network : Network, vm : VMs::VM, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
          details = {"id" => network.id.to_s, "vm" => vm.name}
          Audit.track("private_network.join", actor, network.name, details) do
            Repo.find!(network.id)
            vm = VMs::Repo.find?(vm.id) || raise NotFoundError.new("#{vm.name} was deleted")
            host = Hosts.get(network.host_id)
            JoinRequirements.new.check_joinable!(host, network, vm)
            address, mac = Hotdish.application.network_reservations.reserve(network)
            details["address"] = address
            attached = false
            written = false
            begin
              remember_card(reporter, mac)
              reporter.phase("adding a network card to #{vm.name}")
              host.ensure_private_network(network.key)
              host.attach_private_nic(vm.name, network.key, mac)
              attached = true
              reporter.check_cancelled!
              reporter.phase("giving #{vm.name} the address #{address}")
              profile = VMs::GuestOs.profile_for(vm) || raise RefusedError.new(VMs::GuestOs.refusal(vm, "set up a private network inside it"))
              GuestConfig.write(host, vm.name, profile, network, address, mac)
              written = true
              GuestAccess.new.apply_private!(host, vm, profile, network)
              Repo.add_member(network.id, vm.id, address, mac)
              GuestAccess.new.open_firewall(host, network, vm, profile, mac, reporter)
              reporter.log("#{vm.name} is on #{network.name} as #{address}")
            rescue error
              reporter.log("rolling back: #{error.message}")
              JoinRecovery.new.rollback(host, network, vm, mac, attached, written)
              Repo.remove_member(network.id, vm.id)
              raise error
            ensure
              Hotdish.application.network_reservations.release(network, address, mac)
            end
          end
        end

        private def remember_card(reporter : Jobs::Reporter, mac : String) : Nil
          job_id = reporter.as?(Jobs::DatabaseReporter).try(&.job_id) || return
          Hotdish.db.writer.exec("UPDATE jobs SET params = json_set(params, '$.mac', ?) WHERE id = ?", mac, job_id)
        end
      end
    end
  end
end
