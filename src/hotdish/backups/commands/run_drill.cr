module Hotdish
  module Backups
    module Commands
      class RunDrill
        def initialize(@drill_id : Int64, @vm_id : Int64?, @name : String, @actor : Audit::Actor, @reporter : Jobs::Reporter)
        end

        def call : Nil
          vm_id = @vm_id
          drill = Store.drill(@drill_id) || raise NotFound.new("there's no drill #{@drill_id}")
          vm = vm_id.try { |id| VMs::Repo.find?(id) }
          unless vm
            Store.finish_drill(@drill_id, "failed", "the VM was deleted before the drill started")
            raise Error.new("the VM was deleted before the drill started")
          end
          begin
            @reporter.check_cancelled!
            backup = drill.backup_id.try { |id| Store.backup(id) } || raise NotFound.new("the backup this drill was testing no longer exists")
            host = BackupRequirements.new.online_host(vm.host_id)
            begin
              PresignedRestore.new.run(RestoreRequests.new.drill_request(vm, backup, host, @name), backup, host, @reporter)
            rescue ex
              DrillLeftovers.remove(host, @name, @reporter)
              raise ex
            end
            Store.finish_drill(@drill_id, "passed", nil)
            Audit.record("backup.drill_result", @actor, target: "vm:#{vm.name}", details: {"drill_id" => @drill_id.to_s, "result" => "passed"})
            Monitoring::Alerts.resolve("drill_failed", "vm:#{vm.name}")
            Monitoring::Alerts.resolve("drill_overdue", "vm:#{vm.name}")
          rescue ex : Jobs::Cancelled
            Store.finish_drill(@drill_id, "failed", "cancelled")
            raise ex
          rescue ex
            message = ex.message || ex.class.name
            Store.finish_drill(@drill_id, "failed", message)
            Audit.record("backup.drill_result", @actor, target: "vm:#{vm.name}", details: {"drill_id" => @drill_id.to_s, "error" => message}, result: Audit::Result::Failed)
            Monitoring::Alerts.fire("drill_failed", "vm:#{vm.name}", "restore drill of #{vm.name} failed: #{message}", vm.host_id)
            raise ex
          end
        end
      end
    end
  end
end
