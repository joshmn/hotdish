module Hotdish
  module Backups
    module Commands
      class StartDrill
        def initialize(@vm : VMs::VM, @actor : Audit::Actor = Audit::Actor.system)
        end

        def call : Int64?
          backup = Store.latest_success(@vm.id) || raise NotFound.new("#{@vm.name} has no successful backup to run a drill on")
          S3Targets.for_host(backup.host_id)
          raise Error.new("#{@vm.name} already has a restore drill running") if Store.running_drill?(@vm.id)
          host = BackupRequirements.new.online_host(@vm.host_id)
          vcpus, ram_mb = DrillSize.for(@vm)
          reasons = VMs::Capacity.check(host, vcpus, ram_mb, @vm.disk_gb.to_i64 + ManifestFacts.new.manifest_disks(backup).sum(0_i64) { |entry| ManifestFacts.new.gb_for(entry.virtual_size) })
          unless reasons.empty?
            message = "the restore drill of #{@vm.name} was skipped: #{reasons.join(", ")}"
            Store.insert_drill(@vm.id, backup.id, "skipped", reasons.join(", "))
            Monitoring::Alerts.fire("drill_failed", "vm:#{@vm.name}", message, @vm.host_id)
            Audit.record("backup.drill", @actor, target: "vm:#{@vm.name}", details: {"skipped" => reasons.join(", ")}, result: Audit::Result::Failed)
            return nil
          end
          name = Naming.drill_name(@vm.name, Time.utc)
          RestoreRequests.new.drill_request(@vm, backup, host, name)
          drill_id = Store.insert_drill(@vm.id, backup.id)
          Audit.record("backup.drill", @actor, target: "vm:#{@vm.name}", details: {"drill_id" => drill_id.to_s, "backup_id" => backup.id.to_s})
          vm_id = @vm.id
          job_id = Jobs.enqueue("drill", host_id: @vm.host_id, actor: @actor, vm_id: @vm.id, params: {"drill_id" => drill_id.to_s, "vm" => @vm.name, "drill_vm" => name}, subject: Jobs::Subject.backup(backup.id, backup.vm_name, backup.started_at), slots: [@vm.host_id]) do |reporter|
            Commands::RunDrill.new(drill_id, vm_id, name, @actor, reporter).call
          end
          Store.attach_drill_job(drill_id, job_id)
          job_id
        end
      end
    end
  end
end
