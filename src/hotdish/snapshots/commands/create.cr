module Hotdish
  module Snapshots
    module Commands
      class Create
        def create(vm : VMs::VM, description : String?, actor : Audit::Actor, automatic : Bool = false) : Service::Created
          text = SnapshotName.new.clean_description(description)
          done = Channel(HostTypes::SnapshotInfo | Exception).new(1)
          job_id, taken = queue_create(vm, text, actor, automatic, done)
          select
          when outcome = done.receive
            raise outcome if outcome.is_a?(Exception)
            Service::Created.new(outcome, job_id, taken)
          when timeout(Service.sync_wait)
            Service::Created.new(nil, job_id, taken)
          end
        end

        def create_without_waiting(vm : VMs::VM, description : String?, actor : Audit::Actor) : Service::Created
          text = SnapshotName.new.clean_description(description)
          job_id, taken = queue_create(vm, text, actor, false, Channel(HostTypes::SnapshotInfo | Exception).new(1))
          Service::Created.new(nil, job_id, taken)
        end

        private def queue_create(vm : VMs::VM, text : String, actor : Audit::Actor, automatic : Bool, done : Channel(HostTypes::SnapshotInfo | Exception)) : {Int64, String}
          details = {"description" => text}
          details["automatic"] = "yes" if automatic
          taken = ""
          job_id = Guard.new.refusable("snapshot.create", vm, actor, details) do |current, host|
            existing = host.list_snapshots(current.name)
            check_room!(current, existing)
            name = SnapshotName.new.generated_name(existing.map(&.name))
            taken = name
            details["snapshot"] = name
            params = {"snapshot" => name, "description" => text}
            params["automatic"] = "yes" if automatic
            queued = VMs::Service.enqueue_claimed("snapshot.create", host, current.id, current.name, actor, params) do |reporter|
              run_create(host, current, name, text, actor, reporter, done, automatic)
            end
            Audit.record("snapshot.create", actor, current.name, details.merge({"job_id" => queued.to_s}))
            queued
          end
          {job_id, taken}
        end

        private def run_create(host : Host, vm : VMs::VM, name : String, text : String, actor : Audit::Actor, reporter : Jobs::Reporter, done : Channel(HostTypes::SnapshotInfo | Exception), automatic : Bool) : Nil
          details = {"snapshot" => name, "description" => text}
          details["automatic"] = "yes" if automatic
          begin
            check_room!(vm, host.list_snapshots(vm.name))
            Backups::ChainReset.mark(vm.id, "snapshot taken")
            reporter.phase("taking a snapshot of #{vm.name}")
            info = host.create_snapshot(vm.name, name, text)
            Store.mark_auto(vm.id, name) if automatic
            reporter.log(automatic ? "saved #{name} for the schedule" : "saved #{name}")
            Audit.record("snapshot.created", actor, vm.name, details)
            done.send(info)
          rescue error
            Audit.record("snapshot.created", actor, vm.name, details.merge({"error" => error.message.to_s}), Audit::Result::Failed)
            done.send(error)
            raise error
          end
        end

        private def check_room!(vm : VMs::VM, existing : Array(HostTypes::SnapshotInfo)) : Nil
          return if existing.size < Service::MAX_PER_VM
          raise LimitError.new("#{vm.name} already has #{existing.size} snapshots. Delete one first.")
        end
      end
    end
  end
end
