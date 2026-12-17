module Hotdish
  module VMs
    module Commands
      class RemoveDisk
        def initialize(@vm : VM, @name : String, @typed : String?, @actor : Audit::Actor)
        end

        def call : Nil
          typed = @typed
          vm = @vm
          details = {"disk" => @name}
          Service.guarded(vm, @actor, "vm.disk_remove", details) do |current|
            DiskGuard.new.refuse_moving!(current)
            disk = DiskRepository.new.find?(current.id, @name) || raise NotFoundError.new("#{current.name} has no disk called #{@name}")
            raise ValidationError.new("type #{@name} to confirm removing the disk") unless typed.try(&.strip) == @name
            host = Service.host_for(current)
            DiskGuard.new.refuse_snapshots!(host, current, "remove a disk")
            DiskFilesystem.new.release_mount(host, current, disk) if disk.formatted
            host.remove_data_disk(current.name, HostTypes::DataDisk.new(@name, disk.size_gb, disk.target))
            Hotdish.db.writer.exec("DELETE FROM vm_disks WHERE id = ?", disk.id)
            Backups::ChainReset.mark(current.id, "extra disk removed")
            Pending.refresh(current)
            Repo.publish_state(current.id)
          end
        end
      end
    end
  end
end
