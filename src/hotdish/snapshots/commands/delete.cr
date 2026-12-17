module Hotdish
  module Snapshots
    module Commands
      class Delete
        def initialize(@vm : VMs::VM, @snapshot : String, @actor : Audit::Actor)
        end

        def call : Int64
          snapshot = @snapshot
          details = {"snapshot" => snapshot}
          Guard.new.refusable("snapshot.delete", @vm, @actor, details) do |current, host|
            Guard.new.find!(host, current, snapshot)
            queued = VMs::Service.enqueue_claimed("snapshot.delete", host, current.id, current.name, @actor, {"snapshot" => snapshot}) do |reporter|
              run_delete(host, current, snapshot, @actor, reporter)
            end
            Audit.record("snapshot.delete", @actor, current.name, details.merge({"job_id" => queued.to_s}))
            queued
          end
        end

        private def run_delete(host : Host, vm : VMs::VM, snapshot : String, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
          details = {"snapshot" => snapshot}
          Backups::ChainReset.mark(vm.id, "snapshot deleted")
          Guard.new.completed(host, vm, "snapshot.deleted", actor, details) { host.delete_snapshot(vm.name, snapshot, reporter) }
        end
      end
    end
  end
end
