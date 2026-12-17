module Hotdish
  module VMs
    module Commands
      class GrowDisk
        def initialize(@vm : VM, @name : String, @size_gb : Int64?, @actor : Audit::Actor)
        end

        def call : Disks::Outcome
          size_gb = @size_gb
          vm = @vm
          details = {"disk" => @name, "size_gb" => size_gb.to_s}
          Service.guarded(vm, @actor, "vm.disk_grow", details) do |current|
            DiskGuard.new.refuse_moving!(current)
            disk = DiskRepository.new.find?(current.id, @name) || raise NotFoundError.new("#{current.name} has no disk called #{@name}")
            size = DiskGuard.new.check_size!(size_gb)
            raise ValidationError.new("disks can only grow. #{@name} is #{disk.size_gb} GB, and #{size} GB would shrink it") if size < disk.size_gb
            raise ValidationError.new("#{@name} is already #{size} GB") if size == disk.size_gb
            host = Service.host_for(current)
            live = Capacity.lock.synchronize do
              reasons = Capacity.check(host, 0, 0_i64, size - disk.size_gb)
              raise CapacityError.new(reasons) unless reasons.empty?
              DiskGuard.new.refuse_snapshots!(host, current, "grow a disk")
              grown_live = host.grow_data_disk(current.name, HostTypes::DataDisk.new(@name, size, disk.target))
              Hotdish.db.writer.exec("UPDATE vm_disks SET size_gb = ?, updated_at = unixepoch() WHERE id = ?", size, disk.id)
              grown_live
            end
            Backups::ChainReset.mark(current.id, "extra disk grown")
            Repo.publish_state(current.id)
            grown = DiskRepository.new.find?(current.id, @name).not_nil!
            message = "#{@name} is now #{size} GB."
            if disk.formatted
              message += " " + DiskFilesystem.new.grow_filesystem(host, current, grown, live)
            else
              message += " Grow the filesystem on it from inside #{current.name}."
            end
            Disks::Outcome.new(grown, message)
          end
        end
      end
    end
  end
end
