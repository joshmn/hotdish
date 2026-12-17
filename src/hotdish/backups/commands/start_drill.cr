module Hotdish
  module Backups
    module Commands
      class StartDrill
        def initialize(@vm : VMs::VM, @actor : Audit::Actor = Audit::Actor.system)
        end

        def call : Int64?
          backup = Store.latest_success(@vm.id) || raise NotFound.new("#{@vm.name} has no successful backup to run a drill on")
          S3Targets.for_host(backup.host_id)
          host = BackupRequirements.new.online_host(@vm.host_id)
          size = DrillSize.resources(@vm, backup)
          name = Naming.drill_name(@vm.name, Time.utc)
          drill_id = VMs::Capacity.lock.synchronize do
            raise Error.new("#{@vm.name} already has a restore drill running") if Store.running_drill?(@vm.id)
            reasons = VMs::Capacity.check(host, size.vcpus, size.ram_mb, size.disk_gb)
            return skip(backup, reasons.join(", ")) unless reasons.empty?
            RestoreRequests.new.drill_request(@vm, backup, host, name)
            Store.insert_drill(@vm.id, backup.id)
          end
          begin
            job_id = enqueue(backup, drill_id, name)
          rescue error
            Store.finish_drill(drill_id, "failed", error.message)
            raise error
          end
          Store.attach_drill_job(drill_id, job_id)
          job_id
        end

        private def skip(backup : Backup, reason : String) : Nil
          message = "the restore drill of #{@vm.name} was skipped: #{reason}"
          Store.insert_drill(@vm.id, backup.id, "skipped", reason)
          Monitoring::Alerts.fire("drill_failed", "vm:#{@vm.name}", message, @vm.host_id)
          Audit.record("backup.drill", @actor, target: "vm:#{@vm.name}", details: {"skipped" => reason}, result: Audit::Result::Failed)
        end

        private def enqueue(backup : Backup, drill_id : Int64, name : String) : Int64
          Audit.record("backup.drill", @actor, target: "vm:#{@vm.name}", details: {"drill_id" => drill_id.to_s, "backup_id" => backup.id.to_s})
          vm_id = @vm.id
          Jobs.enqueue("drill", host_id: @vm.host_id, actor: @actor, vm_id: @vm.id, params: {"drill_id" => drill_id.to_s, "vm" => @vm.name, "drill_vm" => name}, subject: Jobs::Subject.backup(backup.id, backup.vm_name, backup.started_at), slots: [@vm.host_id]) do |reporter|
            Commands::RunDrill.new(drill_id, vm_id, name, @actor, reporter).call
          end
        end
      end
    end
  end
end
