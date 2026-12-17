module Hotdish
  module Backups
    module Commands
      class RestoreInPlace
        def initialize(@backup : Backup, @source : VMs::VM?, @actor : Audit::Actor)
        end

        def call : Int64
          source = @source
          vm = source || raise NotFound.new("the VM this backup came from no longer exists, restore it as a new VM instead")
          raise ProtectedError.new("#{vm.name} is protected, turn protection off before restoring over it") if vm.protected
          raise Error.new("#{vm.name} is in rescue mode, leave rescue mode first, then restore over it") if BackupRequirements.new.in_rescue?(vm.id)
          host = BackupRequirements.new.online_host(vm.host_id)
          RestoreRequests.new.in_place_request(vm, @backup, host)
          Chain.reset(vm.id, "restored in place")
          Audit.record("backup.restore", @actor, target: "vm:#{vm.name}", details: {"backup_id" => @backup.id.to_s, "mode" => "in_place"})
          vm_id = vm.id
          vm_name = vm.name
          backup_id = @backup.id
          Jobs.enqueue("restore", host_id: vm.host_id, actor: @actor, vm_id: vm.id, vm_name: vm.name, params: {"backup_id" => @backup.id.to_s, "mode" => "in_place"}, subject: Jobs::Subject.backup(@backup.id, @backup.vm_name, @backup.started_at), slots: [vm.host_id]) do |reporter|
            Commands::RunRestoreInPlace.new(backup_id, vm_id, vm_name, @actor, reporter).call
          end
        end
      end
    end
  end
end
