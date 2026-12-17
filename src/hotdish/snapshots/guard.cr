module Hotdish
  module Snapshots
    class Guard
      def refusable(action : String, vm : VMs::VM, actor : Audit::Actor, details : Hash(String, String), & : VMs::VM, Host -> T) : T forall T
        current = VMs::Repo.find!(vm.id)
        VMs::Service.ensure_ready!(current)
        raise VMs::BusyError.new("#{current.name} is busy with another job, try again in a moment") if VMs::Locks.busy?(current.host_id, current.name)
        yield current, host_for(current)
      rescue error : VMs::Error
        Audit.record(action, actor, vm.name, details.merge({"error" => error.message.to_s}), Audit::Result::Failed)
        raise error
      rescue error : Host::Error
        message = "#{vm.name}: #{error.message}"
        Audit.record(action, actor, vm.name, details.merge({"error" => message}), Audit::Result::Failed)
        raise Error.new(message)
      end

      def host_for(vm : VMs::VM) : Host
        VMs::Service.host_for(vm)
      end

      def find!(host : Host, vm : VMs::VM, snapshot : String) : HostTypes::SnapshotInfo
        raise NotFoundError.new("#{vm.name} has no snapshot called #{snapshot}") unless Service::NAME_PATTERN.matches?(snapshot)
        host.list_snapshots(vm.name).find { |item| item.name == snapshot } || raise NotFoundError.new("#{vm.name} has no snapshot called #{snapshot}")
      end

      def completed(host : Host, vm : VMs::VM, action : String, actor : Audit::Actor, details : Hash(String, String), & : ->) : Nil
        yield
        Audit.record(action, actor, vm.name, details)
        Events.publish("vm:#{vm.name}", "snapshots", {changed: true})
      rescue error : Jobs::Cancelled
        raise error
      rescue error
        Audit.record(action, actor, vm.name, details.merge({"error" => error.message.to_s}), Audit::Result::Failed)
        raise error
      end
    end
  end
end
