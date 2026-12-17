module Hotdish
  module Firewalls
    module Commands
      class Retry
        def initialize(@vm : VMs::VM, @actor : Audit::Actor)
        end

        def call : Int64
          vm = @vm
          raise Error.new("#{vm.name} isn't ready yet. Wait for it to finish setting up") unless vm.ready?
          Audit.record("vm.firewall.retry", @actor, vm.name)
          ApplyJobs.new.enqueue(vm.host_id, [vm.id], @actor, "vm.firewall", vm.id, force: true, subject: Jobs::Subject.vm(vm.id, vm.name))
        end
      end
    end
  end
end
