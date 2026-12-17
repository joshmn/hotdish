module Hotdish
  module VMs
    class DiskGuard
      def refuse_moving!(vm : VM) : Nil
        raise Error.new("#{vm.name} is moving to another host. Change its disks after the move finishes") if Moving.active?(vm.id)
      end

      def check_size!(size_gb : Int64?) : Int64
        size = size_gb || raise ValidationError.new("give the disk a size, like 50G")
        raise ValidationError.new("disks run from 1 to #{Disks::MAX_SIZE_GB} GB") unless size >= 1 && size <= Disks::MAX_SIZE_GB
        size
      end

      def refuse_snapshots!(host : Host, vm : VM, what : String) : Nil
        snapshots = begin
          host.list_snapshots(vm.name)
        rescue Host::Error
          [] of HostTypes::SnapshotInfo
        end
        raise Error.new("delete #{vm.name}'s snapshots first, then #{what}") unless snapshots.empty?
      end
    end
  end
end
