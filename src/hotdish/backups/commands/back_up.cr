module Hotdish
  module Backups
    module Commands
      class BackUp
        def initialize(@vm : VMs::VM, @actor : Audit::Actor, @kind : String = "manual")
        end

        def call : Int64
          targets = begin
            preflight(@vm)
          rescue ex : Error
            record_refusal(@vm, @kind, ex.message || "refused") if @kind == "scheduled"
            raise ex
          end
          backup_id, prefix = Store.begin_backup(@vm.host_id, @vm.id, @vm.name, @kind, Destinations.prefix(targets), Time.utc, targets) || raise Error.new("#{@vm.name} already has a backup running or waiting to start")
          begin
            Audit.record("backup.start", @actor, target: "vm:#{@vm.name}", details: {"backup_id" => backup_id.to_s, "kind" => @kind, "prefix" => prefix})
            vm_id = @vm.id
            job_id = Jobs.enqueue("backup", host_id: @vm.host_id, actor: @actor, vm_id: @vm.id, vm_name: @vm.name, params: {"backup_id" => backup_id.to_s, "kind" => @kind}, subject: backup_subject(backup_id, @vm.name), slots: [@vm.host_id]) do |reporter|
              Commands::RunBackup.new(backup_id, vm_id, @actor, reporter).call
            end
            Store.attach_job(backup_id, job_id)
            job_id
          rescue ex
            Store.fail_backup(backup_id, "failed", ex.message || ex.class.name)
            raise ex
          end
        end

        private def backup_subject(backup_id : Int64, vm_name : String) : Jobs::Subject
          Store.backup(backup_id).try { |row| Jobs::Subject.backup(row.id, row.vm_name, row.started_at) } || Jobs::Subject.backup(backup_id, vm_name, Time.utc.to_unix)
        end

        private def preflight(vm : VMs::VM) : Array(HostTypes::BackupTarget)
          raise Error.new("#{vm.name} is moving to another host, back it up once the move finishes") if VMs::Moving.active?(vm.id)
          raise Error.new("#{vm.name} is in rescue mode, so backups are paused, leave rescue mode first") if BackupRequirements.new.in_rescue?(vm.id)
          targets = Destinations.for_vm(vm.id, vm.host_id)
          host = BackupRequirements.new.online_host(vm.host_id)
          Destinations.check_host(host, targets)
          check_capacity(host, vm)
          targets
        end

        private def check_capacity(host : Host, vm : VMs::VM) : Nil
          reasons = VMs::Capacity.check(host, 0, 0_i64, 0_i64, scratch_bytes: BackupRequirements.new.scratch_needed(host, vm))
          raise CapacityError.new(reasons.join(", ")) unless reasons.empty?
        end

        private def record_refusal(vm : VMs::VM, kind : String, message : String) : Nil
          id = Store.insert_backup(vm.host_id, vm.id, vm.name, kind, "")
          Store.fail_backup(id, "failed", message)
          Monitoring::Alerts.fire("backup_failed", "vm:#{vm.name}", "the backup of #{vm.name} didn't start: #{message}", vm.host_id)
        end
      end
    end
  end
end
