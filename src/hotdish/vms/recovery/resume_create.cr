module Hotdish
  module VMs
    module Recovery
      class ResumeCreate
        def initialize(@job : Jobs::Job, @reporter : Jobs::Reporter, @outcome : Jobs::Resume::Outcome)
        end

        def call : Nil
          vm = Recovery::ProvisionedVM.new.resumed_vm(@job)
          params = @job.text_params
          actor = @job.audit_actor
          address = IpPool.address_for(vm.id)
          Service.complete_create(vm.id, vm.name, address.try(&.id), address.try(&.address) || params["address"]? || "", actor, @reporter) do
            uuid = Recovery::ProvisionedVM.new.provisioned_uuid(@outcome, vm)
            host = Service.host_for(vm)
            Networking.network_spec_for(vm.id, vm.mac, Service.bridge_for(host)).try { |network| Provisioning.new.after_provision(host, vm.id, network, @reporter) }
            uuid
          end
          networks = (params["private_network_ids"]? || "").split(',').compact_map(&.to_i64?).compact_map { |id| PrivateNetworks::Repo.find?(id) }
          Provisioning.new.join_private_networks(vm.id, networks, actor, @reporter)
        end
      end
    end
  end
end
