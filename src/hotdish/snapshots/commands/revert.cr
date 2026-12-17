module Hotdish
  module Snapshots
    module Commands
      class Revert
        def initialize(@vm : VMs::VM, @snapshot : String, @typed_name : String?, @actor : Audit::Actor)
        end

        def call : Int64
          typed_name = @typed_name
          snapshot = @snapshot
          details = {"snapshot" => snapshot}
          Guard.new.refusable("snapshot.revert", @vm, @actor, details) do |current, host|
            raise ValidationError.new("type #{current.name} to confirm the rollback") unless typed_name == current.name
            raise VMs::ProtectedError.new("#{current.name} is protected. Turn protection off before rolling it back") if current.protected?
            found = Guard.new.find!(host, current, snapshot)
            details["created_at"] = found.created_at.to_s
            created_at = found.created_at
            queued = VMs::Service.enqueue_claimed("snapshot.revert", host, current.id, current.name, @actor, {"snapshot" => snapshot}) do |reporter|
              run_revert(host, current, snapshot, @actor, reporter, created_at)
            end
            Audit.record("snapshot.revert", @actor, current.name, details.merge({"job_id" => queued.to_s}))
            queued
          end
        end

        private def run_revert(host : Host, vm : VMs::VM, snapshot : String, actor : Audit::Actor, reporter : Jobs::Reporter, created_at : Int64 = Time.utc.to_unix) : Nil
          details = {"snapshot" => snapshot}
          Backups::ChainReset.mark(vm.id, "snapshot rolled back")
          Guard.new.completed(host, vm, "snapshot.reverted", actor, details) { host.revert_snapshot(vm.name, snapshot, reporter) }
          MovedNetwork.restore(host, vm, created_at, reporter)
        end
      end
    end
  end
end
