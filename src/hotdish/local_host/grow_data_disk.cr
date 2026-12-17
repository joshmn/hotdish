module Hotdish
  class LocalHost < Host
    class GrowDataDisk
      def initialize(@host : LocalHost)
      end

      def grow_data_disk(name : String, disk : HostTypes::DataDisk) : Bool
        DataDiskChecks.new.check_data_disk!(name, disk)
        @host.disk_settler.settle_disks(name)
        DataDiskChecks.new.refuse_data_disk_snapshots!(name, "growing a disk")
        path = Paths.data_disk(name, disk.name)
        path = DiskPlaces.path(name, path)
        place = DiskPlaces.for(name).find { |found| found.source == path }
        raise NotFound.new("#{name} has no disk called #{disk.name}") unless File.exists?(path)
        up = @host.inventory.domain_up?(name)
        @host.disk_settler.reclaim_disks(name) unless up
        wanted = disk.size_gb * GIB
        current = place ? @host.disk_inventory.current_size(name, place.target) : @host.disk_inventory.virtual_size(path, force: true)
        raise Error.new("disks can only grow: #{disk.name} is already #{current // GIB} GB, so #{disk.size_gb} GB is too small") if wanted < current
        Backups::Checkpoints.invalidate(name, "an extra disk is being grown") unless wanted == current
        live_target = up ? DataDiskChecks.new.live_disk_rows(name).find { |row| row.source == path }.try(&.target) : nil
        grown = if live_target
                  Virsh.run!(["blockresize", name, live_target, "#{wanted // 1024}KiB"]) unless wanted == current
                  true
                else
                  @host.disk_settler.reclaim_disks(name) if place
                  @host.disk_settler.need_writable!(name, path, "growing this disk")
                  Shell.run!("qemu-img", ["resize", path, wanted.to_s], timeout: 5.minutes) unless wanted == current
                  false
                end
        DiskPlaces.update(name, path, &.copy_with(bytes: wanted)) if place
        @host.disk_inventory.invalidate(path)
        grown
      end
    end
  end
end
