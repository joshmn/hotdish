module Hotdish
  module VMs
    module Recovery
      class ProvisionedVM
        def resumed_vm(job : Jobs::Job) : VM
          vm_id = job.vm_id || raise Error.new("the VM for this job no longer exists")
          Repo.find?(vm_id) || raise Error.new("the VM for this job no longer exists")
        end

        def provisioned_uuid(outcome : Jobs::Resume::Outcome, vm : VM) : String
          outcome.value!.as_s? || raise Error.new("the host sent back something unexpected for #{vm.name}")
        end
      end
    end
  end
end
