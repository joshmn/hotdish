module Hotdish
  module VMs
    class DiskFilesystem
      def filesystem_for(vm : VM) : String
        profile = GuestOs.profile_for(vm)
        return Disks::AUTO unless profile
        Disks::XFS_FAMILIES.includes?(profile.family) ? "xfs" : "ext4"
      end

      def format_refusal(vm : VM) : String?
        return nil unless GuestOs.iso?(vm)
        install = IsoInstalls.find?(vm.id)
        return nil unless install
        if install.windows
          return "#{vm.name} runs Windows, and Hot Dish only formats disks inside Linux. Set the disk up in Disk Management inside #{vm.name}"
        end
        if install.osinfo.starts_with?("freebsd")
          return "#{vm.name} runs FreeBSD, and Hot Dish only formats disks inside Linux. Set the disk up from inside #{vm.name}"
        end
        nil
      end

      def format_steps(name : String, filesystem : String = "ext4") : Array(String)
        made = case filesystem
               when Disks::AUTO then "make an ext4 filesystem on it labeled #{name} (XFS if the VM has no ext4 tools)"
               when "xfs"       then "make an XFS filesystem on it labeled #{name}"
               else                  "make an ext4 filesystem on it labeled #{name}"
               end
        line = filesystem == Disks::AUTO ? "#{DataDiskNames.fstab_line(name)} (xfs and 0 0 for XFS)" : DataDiskNames.fstab_line(name, filesystem)
        [
          "check that #{DataDiskNames.by_id(name)} is empty, and stop if anything is on it",
          made,
          "create #{DataDiskNames.mount_point(name)}",
          "add this line to /etc/fstab: #{line}",
          "mount it at #{DataDiskNames.mount_point(name)}",
        ]
      end

      def manual_grow(vm : VM, disk : Disks::Disk) : String
        case filesystem_for(vm)
        when "xfs"       then "sudo xfs_growfs #{disk.mount_point}"
        when Disks::AUTO then "sudo resize2fs #{disk.by_id} (or sudo xfs_growfs #{disk.mount_point} for XFS)"
        else                  "sudo resize2fs #{disk.by_id}"
        end
      end

      def grow_filesystem(host : Host, vm : VM, disk : Disks::Disk, live : Bool) : String
        manual = manual_grow(vm, disk)
        unless live && host.agent_ping(vm.name)
          return "To grow the filesystem, run #{manual} inside #{vm.name} after it starts."
        end
        result = host.exec(vm.name, ["/bin/sh", "-c", GuestScripts::DiskGrow.build(disk.name)], timeout: 5.minutes)
        if result.exit_code == 0
          "The filesystem at #{disk.mount_point} grew with it."
        else
          "Couldn't grow the filesystem (#{guest_reason(result)}). Run #{manual} inside #{vm.name}."
        end
      rescue error : Host::Error
        "Couldn't grow the filesystem (#{error.message}). Run #{manual} inside #{vm.name}."
      end

      def release_mount(host : Host, vm : VM, disk : Disks::Disk) : Nil
        info = host.domain(vm.name)
        return unless info && info.state.up? && host.agent_ping(vm.name)
        result = host.exec(vm.name, ["/bin/sh", "-c", GuestScripts::DiskRelease.build(disk.name)], timeout: 1.minute)
        return if result.exit_code == 0
        raise Error.new("couldn't unmount #{disk.name} inside #{vm.name}: #{guest_reason(result)}. Stop whatever is using #{disk.mount_point}, or shut #{vm.name} down, and try again")
      end

      def guest_reason(result : HostTypes::ExecResult) : String
        text = result.stderr.strip.presence || result.stdout.strip.presence || "exit code #{result.exit_code}"
        text.lines.last? || text
      end
    end
  end
end
