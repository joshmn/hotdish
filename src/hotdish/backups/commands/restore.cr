module Hotdish
  module Backups
    module Commands
      class Restore
        def initialize(@backup_id : Int64, @mode : String, @confirm : String?, @new_name : String?, @actor : Audit::Actor, @host_id : Int64? = nil, @address : String? = nil)
        end

        def call : Int64
          address = @address
          host_id = @host_id
          new_name = @new_name
          confirm = @confirm
          backup = Store.backup(@backup_id) || raise NotFound.new("there's no backup #{@backup_id}")
          raise Error.new("backup #{@backup_id} is #{backup.status}, only successful VM backups can be restored") unless backup.restorable?
          case @mode
          when "in_place"
            unless confirm && confirm == backup.vm_name
              raise ValidationError.new("restoring in place overwrites the disks of #{backup.vm_name}, type #{backup.vm_name} to confirm")
            end
            raise ValidationError.new("a host or address can only be picked when restoring as a new VM") if host_id || address.presence
          when "new"
            raise ValidationError.new("restoring as a new VM needs a name") if (new_name || "").strip.empty?
          else
            raise ValidationError.new("mode must be in_place or new")
          end
          S3Targets.for_host(backup.host_id)
          source = backup.vm_id.try { |id| VMs::Repo.find?(id) }
          @mode == "in_place" ? Commands::RestoreInPlace.new(backup, source, @actor).call : Commands::RestoreAsNew.new(backup, source, new_name, @actor, host_id || backup.host_id, address.presence).call
        end
      end
    end
  end
end
