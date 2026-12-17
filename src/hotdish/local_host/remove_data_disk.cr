module Hotdish
  class LocalHost < Host
    class RemoveDataDisk
      def initialize(@host : LocalHost)
      end

      def remove_data_disk(name : String, disk : HostTypes::DataDisk) : Nil
        DataDiskChecks.new.check_data_disk!(name, disk)
        @host.disk_settler.settle_disks(name)
        DataDiskChecks.new.refuse_data_disk_snapshots!(name, "removing a disk")
        Backups::Checkpoints.invalidate(name, "an extra disk is being removed")
        path = DiskPlaces.path(name, Paths.data_disk(name, disk.name))
        if @host.inventory.domain_up?(name) && (live = DataDiskChecks.new.live_disk_rows(name).find { |row| row.source == path })
          Virsh.run!(["detach-disk", name, live.target, "--live"], timeout: Virsh::DEFAULT_TIMEOUT)
          deadline = Time.instant + @host.data_disk_detach_wait
          while DataDiskChecks.new.live_disk_rows(name).any? { |row| row.source == path }
            if Time.instant >= deadline
              raise Error.new("#{name} didn't let go of #{disk.name}, so nothing was removed. unmount it inside #{name} and try again, or shut #{name} down first")
            end
            sleep @host.poll_interval
          end
        end
        if configured = DataDiskChecks.new.config_disk_rows(name).find { |row| row.source == path }
          Virsh.run!(["detach-disk", name, configured.target, "--config"], timeout: Virsh::DEFAULT_TIMEOUT)
        end
        if DiskPlaces.outside?(name, path)
          begin
            DiskOwner.delete_outside(name, path)
          rescue error : DiskOwner::Error
            raise Error.new("#{disk.name} is off #{name}, but its file is still there: #{error.message}")
          end
          DiskPlaces.update(name, path) { nil }
        else
          File.delete?(path)
        end
        @host.disk_inventory.invalidate(path)
      end
    end
  end
end
