module Hotdish
  module VMs
    module Commands
      class Remove
        def delete(vm : VM, typed_name : String, actor : Audit::Actor) : Int64
          Service.guarded(vm, actor, "vm.delete", ready: false) do |current|
            raise ValidationError.new("type #{current.name} to confirm the delete") unless typed_name == current.name
            raise ProtectedError.new("#{current.name} is protected, so it can't be deleted. Turn protection off first") if current.protected?
            raise Error.new("#{current.name} is still being created. Let it finish or fail, then clean it up") if current.provisioning?
            raise Error.new("#{current.name} is already being deleted") if current.deleting?
            raise Error.new("#{current.name} is in rescue mode. Leave rescue mode first, then delete it") if current.rescue?
            begin_removal(current, actor, "vm.delete", "vm.deleted")
          end
        end

        def cleanup(vm : VM, typed_name : String, actor : Audit::Actor) : Int64
          Service.guarded(vm, actor, "vm.cleanup", ready: false) do |current|
            raise ValidationError.new("type #{current.name} to confirm the cleanup") unless typed_name == current.name
            raise Error.new("#{current.name} didn't fail, so there's nothing to clean up") unless current.failed?
            begin_removal(current, actor, "vm.cleanup", "vm.cleaned")
          end
        end

        private def begin_removal(vm : VM, actor : Audit::Actor, kind : String, done_action : String) : Int64
          host = Service.host_for(vm)
          previous = vm.status
          Repo.set_status(vm.id, "deleting")
          begin
            enqueue_removal(vm, host, actor, kind, done_action)
          rescue error
            Repo.set_status(vm.id, previous)
            raise error
          end
        end

        private def enqueue_removal(vm : VM, host : Host, actor : Audit::Actor, kind : String, done_action : String) : Int64
          Service.enqueue_claimed(kind, host, vm.id, vm.name, actor, {} of String => String) do |reporter|
            run_removal(vm, host, actor, done_action, reporter)
          end
        end

        private def run_removal(vm : VM, host : Host, actor : Audit::Actor, done_action : String, reporter : Jobs::Reporter) : Nil
          begin
            drop_snapshots(host, vm, reporter)
            reporter.phase("removing the VM and its disk")
            begin
              host.remove_domain(vm.name)
            rescue Host::NotFound
              reporter.log("#{vm.name} isn't on the host anymore, nothing to remove there")
            end
            GuestCleanup.new.remove_tailscale_device(vm, reporter)
            GuestCleanup.new.forget_known_hosts(vm, reporter)
            reporter.phase("releasing its address")
            Hotdish.db.transaction do |conn|
              IpPool.release_in(conn, vm.id)
              conn.exec("DELETE FROM vms WHERE id = ?", vm.id)
            end
            Events.publish("vm:#{vm.name}", "deleted", {name: vm.name})
            Audit.record(done_action, actor, vm.name, {"host" => host.name})
            Vlans.cleanup_unused(host.id, actor)
          rescue error
            Repo.set_status(vm.id, "failed")
            Audit.record(done_action, actor, vm.name, {"error" => error.message.to_s}, Audit::Result::Failed)
            raise error
          end
        end

        private def drop_snapshots(host : Host, vm : VM, reporter : Jobs::Reporter) : Nil
          host.delete_all_snapshots(vm.name, reporter)
        rescue Host::NotFound
        rescue error
          Log.warn { "couldn't delete #{vm.name}'s snapshots before removing it: #{error.message}" }
          reporter.log("couldn't delete #{vm.name}'s snapshots, carrying on: #{error.message}")
        end
      end
    end
  end
end
