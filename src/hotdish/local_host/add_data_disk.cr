module Hotdish
  class LocalHost < Host
    class AddDataDisk
      def initialize(@host : LocalHost)
      end

      def add_data_disk(name : String, disk : HostTypes::DataDisk) : HostTypes::DiskAttach
        DataDiskChecks.new.check_data_disk!(name, disk)
        raise Error.new("#{disk.size_gb} GB isn't a disk size Hot Dish can make") unless disk.size_gb > 0 && disk.size_gb <= DATA_DISK_MAX_GB
        path = Paths.data_disk(name, disk.name)
        raise Error.new("#{path} already exists, so #{name} may already have a disk called #{disk.name}") if File.exists?(path)
        taken = (DataDiskChecks.new.config_disk_rows(name) + DataDiskChecks.new.live_disk_rows(name)).map(&.target).to_set
        target = DATA_DISK_TARGETS.find { |candidate| !taken.includes?(candidate) } || raise Error.new("#{name} has no free disk slots left (it can have at most #{DATA_DISK_TARGETS.size} extra disks)")
        Backups::Checkpoints.invalidate(name, "an extra disk is being added")
        Dir.mkdir_p(Paths.disks)
        Shell.run!("qemu-img", ["create", "-f", "qcow2", path, "#{disk.size_gb}G"], timeout: IMAGE_TIMEOUT)
        device = LocalHost.data_disk_xml(path, target, disk.name)
        live = false
        begin
          if @host.inventory.domain_up?(name)
            both = Virsh.run(["attach-device", name, "/dev/stdin", "--live", "--config"], input: device, timeout: Virsh::DEFAULT_TIMEOUT)
            if both.success?
              live = true
            else
              Log.warn { "couldn't hot add #{disk.name} to #{name}, it attaches on the next start: #{both.stderr.strip}" }
              Virsh.run!(["attach-device", name, "/dev/stdin", "--config"], input: device, timeout: Virsh::DEFAULT_TIMEOUT)
            end
          else
            Virsh.run!(["attach-device", name, "/dev/stdin", "--config"], input: device, timeout: Virsh::DEFAULT_TIMEOUT)
          end
        rescue error
          File.delete?(path)
          raise error
        end
        @host.disk_inventory.invalidate(path)
        HostTypes::DiskAttach.new(target, live)
      end
    end
  end
end
