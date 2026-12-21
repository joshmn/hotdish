module Hotdish
  module Backups
    module Commands
      class RunRestoreInPlace
        def initialize(@backup_id : Int64, @vm_id : Int64?, @vm_name : String, @actor : Audit::Actor, @reporter : Jobs::Reporter)
        end

        def call : Nil
          vm_id = @vm_id
          id = vm_id || raise Error.new("#{@vm_name} was deleted before the restore started")
          FinishRestoreInPlace.new(id, @vm_name, @backup_id, @actor, @reporter).call do
            @reporter.check_cancelled!
            vm = VMs::Repo.find?(id) || raise Error.new("#{@vm_name} was deleted before the restore started")
            backup = Store.backup(@backup_id) || raise NotFound.new("there's no backup #{@backup_id}")
            host = BackupRequirements.new.online_host(vm.host_id)
            PresignedRestore.new.run(RestoreRequests.new.in_place_request(vm, backup, host), backup, host, @reporter)
            {backup, host}
          end
        end
      end
    end
  end
end
