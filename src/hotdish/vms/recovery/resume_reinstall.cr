module Hotdish
  module VMs
    module Recovery
      class ResumeReinstall
        def initialize(@job : Jobs::Job, @reporter : Jobs::Reporter, @outcome : Jobs::Resume::Outcome)
        end

        def call : Nil
          vm = Recovery::ProvisionedVM.new.resumed_vm(@job)
          params = @job.text_params
          actor = @job.audit_actor
          Service.complete_reinstall(Service.host_for(vm), vm, params["image"]? || "", params["address"]? || IpPool.address_for(vm.id).try(&.address) || "", actor, @reporter) do
            Recovery::ProvisionedVM.new.provisioned_uuid(@outcome, vm)
          end
        end
      end
    end
  end
end
