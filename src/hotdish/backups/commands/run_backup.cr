module Hotdish
  module Backups
    module Commands
      class RunBackup
        def initialize(@backup_id : Int64, @vm_id : Int64?, @actor : Audit::Actor, @reporter : Jobs::Reporter)
        end

        def call : Nil
          vm_id = @vm_id
          backup = Store.backup(@backup_id) || raise NotFound.new("there's no backup #{@backup_id}")
          FinishBackup.new.settle_backup(@backup_id, backup.vm_name, backup.host_id, @actor) do
            @reporter.check_cancelled!
            vm = vm_id.try { |id| VMs::Repo.find?(id) } || raise Error.new("#{backup.vm_name} was deleted before its backup started")
            host = BackupRequirements.new.online_host(vm.host_id)
            targets = Copies.targets(backup)
            Destinations.check_host(host, targets)
            plan = BackupRequirements.new.chain_plan(vm, host)
            if parent = plan.try(&.parent)
              previous = Store.backup_for_prefix(parent.object_prefix)
              unless previous && Copies.ids(previous.id, "succeeded") == targets.map(&.id)
                plan = HostTypes::ChainPlan.new(true)
              end
            end
            Store.plan_parent(@backup_id, plan.try(&.parent).try(&.object_prefix))
            request = HostTypes::BackupRequest.new(vm.name, backup.object_prefix, targets.first.s3, Keys.age_recipient, ManifestFacts.new.manifest_extra(vm), plan, stream?(vm, host, @reporter), targets)
            host.backup(request, @reporter)
          end
          FinishBackup.new.after_backup(@backup_id, vm_id || backup.vm_id || 0_i64, backup.vm_name, @actor, @reporter)
        end

        private def stream?(vm : VMs::VM, host : Host, reporter : Jobs::Reporter) : Bool
          return false unless Store.schedule(vm.id).stream?
          return true if host.supports?(Service::STREAM_FEATURE)
          reporter.log("update #{host.name} to stream backups directly, its agent is too old, so this one is copied on the host first")
          false
        end
      end
    end
  end
end
