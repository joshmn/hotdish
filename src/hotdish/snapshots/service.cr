require "../vms/service"
require "../jobs/runner"
require "./errors"
require "../backups/chain_reset"
require "./store"
require "./moved_network"

module Hotdish
  module Snapshots
    module Service
      MAX_PER_VM      =   5
      MAX_DESCRIPTION = 200
      NAME_PATTERN    = /\Ahd-\d{8}T\d{6}Z\z/

      class_property sync_wait : Time::Span = 20.seconds

      record Created, snapshot : HostTypes::SnapshotInfo?, job_id : Int64, name : String = ""

      def self.list(vm : VMs::VM) : Array(HostTypes::SnapshotInfo)
        host_for(vm).list_snapshots(vm.name)
      end

      def self.frozen?(vm : VMs::VM) : Bool
        host = host_for(vm)
        (host.domain(vm.name).try(&.state.up?) || false) && host.agent_ping(vm.name)
      rescue Host::Error | VMs::Error
        false
      end

      def self.generated_name(taken : Array(String), now : Time = Time.utc) : String
        moment = now
        name = "hd-#{moment.to_s("%Y%m%dT%H%M%SZ")}"
        while taken.includes?(name)
          moment += 1.second
          name = "hd-#{moment.to_s("%Y%m%dT%H%M%SZ")}"
        end
        name
      end

      def self.clean_description(text : String?) : String
        cleaned = (text || "").gsub(/[[:cntrl:]]+/, " ").strip
        raise ValidationError.new("the description can be at most #{MAX_DESCRIPTION} characters") if cleaned.size > MAX_DESCRIPTION
        cleaned
      end

      def self.create(vm : VMs::VM, description : String?, actor : Audit::Actor, automatic : Bool = false) : Created
        text = clean_description(description)
        done = Channel(HostTypes::SnapshotInfo | Exception).new(1)
        job_id, taken = queue_create(vm, text, actor, automatic, done)
        select
        when outcome = done.receive
          raise outcome if outcome.is_a?(Exception)
          Created.new(outcome, job_id, taken)
        when timeout(sync_wait)
          Created.new(nil, job_id, taken)
        end
      end

      def self.create_without_waiting(vm : VMs::VM, description : String?, actor : Audit::Actor) : Created
        text = clean_description(description)
        job_id, taken = queue_create(vm, text, actor, false, Channel(HostTypes::SnapshotInfo | Exception).new(1))
        Created.new(nil, job_id, taken)
      end

      private def self.queue_create(vm : VMs::VM, text : String, actor : Audit::Actor, automatic : Bool, done : Channel(HostTypes::SnapshotInfo | Exception)) : {Int64, String}
        details = {"description" => text}
        details["automatic"] = "yes" if automatic
        taken = ""
        job_id = refusable("snapshot.create", vm, actor, details) do |current, host|
          existing = host.list_snapshots(current.name)
          check_room!(current, existing)
          name = generated_name(existing.map(&.name))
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

      def self.revert(vm : VMs::VM, snapshot : String, typed_name : String?, actor : Audit::Actor) : Int64
        details = {"snapshot" => snapshot}
        refusable("snapshot.revert", vm, actor, details) do |current, host|
          raise ValidationError.new("type #{current.name} to confirm the rollback") unless typed_name == current.name
          raise VMs::ProtectedError.new("#{current.name} is protected. Turn protection off before rolling it back") if current.protected?
          found = find!(host, current, snapshot)
          details["created_at"] = found.created_at.to_s
          created_at = found.created_at
          queued = VMs::Service.enqueue_claimed("snapshot.revert", host, current.id, current.name, actor, {"snapshot" => snapshot}) do |reporter|
            run_revert(host, current, snapshot, actor, reporter, created_at)
          end
          Audit.record("snapshot.revert", actor, current.name, details.merge({"job_id" => queued.to_s}))
          queued
        end
      end

      def self.delete(vm : VMs::VM, snapshot : String, actor : Audit::Actor) : Int64
        details = {"snapshot" => snapshot}
        refusable("snapshot.delete", vm, actor, details) do |current, host|
          find!(host, current, snapshot)
          queued = VMs::Service.enqueue_claimed("snapshot.delete", host, current.id, current.name, actor, {"snapshot" => snapshot}) do |reporter|
            run_delete(host, current, snapshot, actor, reporter)
          end
          Audit.record("snapshot.delete", actor, current.name, details.merge({"job_id" => queued.to_s}))
          queued
        end
      end

      def self.host_for(vm : VMs::VM) : Host
        VMs::Service.host_for(vm)
      end

      private def self.refusable(action : String, vm : VMs::VM, actor : Audit::Actor, details : Hash(String, String), & : VMs::VM, Host -> T) : T forall T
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

      private def self.check_room!(vm : VMs::VM, existing : Array(HostTypes::SnapshotInfo)) : Nil
        return if existing.size < MAX_PER_VM
        raise LimitError.new("#{vm.name} already has #{existing.size} snapshots. Delete one first.")
      end

      private def self.find!(host : Host, vm : VMs::VM, snapshot : String) : HostTypes::SnapshotInfo
        raise NotFoundError.new("#{vm.name} has no snapshot called #{snapshot}") unless NAME_PATTERN.matches?(snapshot)
        host.list_snapshots(vm.name).find { |item| item.name == snapshot } || raise NotFoundError.new("#{vm.name} has no snapshot called #{snapshot}")
      end

      private def self.run_create(host : Host, vm : VMs::VM, name : String, text : String, actor : Audit::Actor, reporter : Jobs::Reporter, done : Channel(HostTypes::SnapshotInfo | Exception), automatic : Bool) : Nil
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

      private def self.run_revert(host : Host, vm : VMs::VM, snapshot : String, actor : Audit::Actor, reporter : Jobs::Reporter, created_at : Int64 = Time.utc.to_unix) : Nil
        details = {"snapshot" => snapshot}
        Backups::ChainReset.mark(vm.id, "snapshot rolled back")
        completed(host, vm, "snapshot.reverted", actor, details) { host.revert_snapshot(vm.name, snapshot, reporter) }
        MovedNetwork.restore(host, vm, created_at, reporter)
      end

      private def self.run_delete(host : Host, vm : VMs::VM, snapshot : String, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
        details = {"snapshot" => snapshot}
        Backups::ChainReset.mark(vm.id, "snapshot deleted")
        completed(host, vm, "snapshot.deleted", actor, details) { host.delete_snapshot(vm.name, snapshot, reporter) }
      end

      private def self.completed(host : Host, vm : VMs::VM, action : String, actor : Audit::Actor, details : Hash(String, String), & : ->) : Nil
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
