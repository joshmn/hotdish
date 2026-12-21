module Hotdish
  module Backups
    class FinishBackup
      def settle_backup(backup_id : Int64, vm_name : String, host_id : Int64, actor : Audit::Actor, & : -> HostTypes::BackupResult) : Nil
        result = yield
        unless Store.succeed_backup(backup_id, result)
          raise Error.new(Store.backup(backup_id).try(&.error) || "the panel couldn't verify the backup's list of earlier backups")
        end
      rescue ex : Jobs::Cancelled
        Store.fail_backup(backup_id, "cancelled", "cancelled")
        Audit.record("backup.cancelled", actor, target: "vm:#{vm_name}", details: {"backup_id" => backup_id.to_s})
        raise ex
      rescue ex
        message = ex.message || ex.class.name
        Store.fail_backup(backup_id, "failed", message)
        Audit.record("backup.complete", actor, target: "vm:#{vm_name}", details: {"backup_id" => backup_id.to_s, "error" => message}, result: Audit::Result::Failed)
        Monitoring::Alerts.fire("backup_failed", "vm:#{vm_name}", "the backup of #{vm_name} failed: #{message}", host_id)
        raise ex
      end

      def after_backup(backup_id : Int64, vm_id : Int64, vm_name : String, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
        backup = Store.backup(backup_id)
        guarded("audit") { Audit.record("backup.complete", actor, target: "vm:#{vm_name}", details: {"backup_id" => backup_id.to_s, "size_bytes" => backup.try(&.size_bytes).to_s, "sha256" => backup.try(&.sha256).to_s}) }
        guarded("alert") do
          if warning = Copies.warning(backup_id)
            reporter.log(warning)
            Monitoring::Alerts.fire("backup_failed", "vm:#{vm_name}", warning, backup.try(&.host_id))
          else
            Monitoring::Alerts.resolve("backup_failed", "vm:#{vm_name}")
          end
        end
        guarded("prune") { Pruner.run(vm_id, vm_name, reporter) }
      end

      private def guarded(what : String, &) : Nil
        yield
      rescue ex
        Log.error(exception: ex) { "the backup finished but the #{what} step failed" }
      end
    end
  end
end
