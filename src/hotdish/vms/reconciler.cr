require "./errors"
require "./vm"
require "./ip_pool"
require "./service"

module Hotdish
  module VMs
    module Reconciler
      INTERRUPTED = "interrupted by restart"

      def self.run_on_boot : Nil
        Jobs.orphaned.each do |job|
          reconcile(job)
        rescue error
          Log.error(exception: error) { "couldn't reconcile job #{job.id}" }
          Jobs.finish(job.id, "failed", INTERRUPTED)
        end
      end

      private def self.reconcile(job : Jobs::Job) : Nil
        vm = job.vm_id.try { |id| Repo.find?(id) }
        if vm && job.kind == "vm.create" && created?(vm, job)
          finish_create(vm, job)
        else
          interrupt(vm, job)
        end
      end

      private def self.created?(vm : VM, job : Jobs::Job) : Bool
        host = Hosts.get?(job.host_id)
        return false unless host
        info = host.domain(vm.name)
        return false unless info && info.state.up?
        host.agent_ping(vm.name)
      rescue Host::Error
        false
      end

      private def self.finish_create(vm : VM, job : Jobs::Job) : Nil
        reporter = Jobs::DatabaseReporter.new(job.id)
        reporter.log("hotdish restarted while #{vm.name} was being created, but the domain is up and the guest agent answers, so it is finished")
        host = Hosts.get(job.host_id)
        info = host.domain(vm.name)
        Hotdish.db.writer.exec("UPDATE vms SET uuid = COALESCE(?, uuid), updated_at = CAST(strftime('%s', 'now') AS INTEGER) WHERE id = ?", info.try(&.uuid), vm.id)
        IpPool.address_for(vm.id).try { |address| IpPool.mark_used(address.id) }
        Service.refresh_guest_info(vm)
        Repo.set_status(vm.id, "ready")
        Audit.record("vm.created", Audit::Actor.system, vm.name, {"recovered" => "true", "job_id" => job.id.to_s})
        Jobs.finish(job.id, "succeeded")
      end

      private def self.interrupt(vm : VM?, job : Jobs::Job) : Nil
        reporter = Jobs::DatabaseReporter.new(job.id)
        reporter.log(INTERRUPTED)
        if vm
          case job.kind
          when "vm.create", "vm.delete", "vm.cleanup"
            Repo.set_status(vm.id, "failed")
          when "vm.change_ip"
            release_pending_address(vm)
          end
          Audit.record(job.kind, Audit::Actor.system, vm.name, {"error" => INTERRUPTED, "job_id" => job.id.to_s}, Audit::Result::Failed)
        end
        Jobs.finish(job.id, "failed", INTERRUPTED)
      end

      private def self.release_pending_address(vm : VM) : Nil
        used = Hotdish.db.reader.scalar("SELECT COUNT(*) FROM ips WHERE vm_id = ? AND state = 'used'", vm.id).as(Int64)
        return if used == 0
        Hotdish.db.writer.exec(
          "UPDATE ips SET state = 'free', vm_id = NULL, updated_at = CAST(strftime('%s', 'now') AS INTEGER) WHERE vm_id = ? AND state = 'reserved'", vm.id
        )
      end
    end
  end
end
