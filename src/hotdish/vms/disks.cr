require "json"
require "./service"
require "./guest_os"
require "./iso_installs"
require "../data_disk_names"
require "../backups/chain_reset"

module Hotdish
  module VMs
    module Disks
      MAX_DISKS   =         8
      MAX_SIZE_GB = 65536_i64

      record Disk,
        id : Int64,
        vm_id : Int64,
        name : String,
        target : String,
        size_gb : Int64,
        formatted : Bool,
        pending_start : Bool,
        created_at : Int64 do
        include JSON::Serializable

        def by_id : String
          DataDiskNames.by_id(name)
        end

        def device : String
          "/dev/#{target}"
        end

        def mount_point : String
          DataDiskNames.mount_point(name)
        end
      end

      record Outcome, disk : Disk, message : String

      COLUMNS = "id, vm_id, name, target, size_gb, formatted, pending_start, created_at"

      XFS_FAMILIES = Set{"almalinux", "rocky"}
      AUTO         = "auto"

      def self.refuse_moving!(vm : VM) : Nil
        raise Error.new("#{vm.name} is moving to another host. Change its disks after the move finishes") if Moving.active?(vm.id)
      end

      def self.list(vm_id : Int64) : Array(Disk)
        Hotdish.db.reader.query_all("SELECT #{COLUMNS} FROM vm_disks WHERE vm_id = ? ORDER BY target, id", vm_id) { |rs| row(rs) }
      end

      def self.find?(vm_id : Int64, name : String) : Disk?
        Hotdish.db.reader.query_one?("SELECT #{COLUMNS} FROM vm_disks WHERE vm_id = ? AND name = ?", vm_id, name) { |rs| row(rs) }
      end

      def self.total_gb(vm_id : Int64) : Int64
        Hotdish.db.reader.query_one("SELECT COALESCE(SUM(size_gb), 0) FROM vm_disks WHERE vm_id = ?", vm_id, as: Int64)
      end

      def self.totals : Hash(Int64, Int64)
        Hotdish.db.reader.query_all("SELECT vm_id, SUM(size_gb) FROM vm_disks GROUP BY vm_id") { |rs| {rs.read(Int64), rs.read(Int64)} }.to_h
      end

      def self.add(vm : VM, name : String?, size_gb : Int64?, actor : Audit::Actor) : Outcome
        clean = (name || "").strip.downcase
        details = {"disk" => clean, "size_gb" => size_gb.to_s}
        Service.guarded(vm, actor, "vm.disk_add", details) do |current|
          refuse_moving!(current)
          raise ValidationError.new(DataDiskNames::RULES) unless DataDiskNames.valid?(clean)
          size = check_size!(size_gb)
          raise ValidationError.new("#{current.name} already has a disk called #{clean}") if find?(current.id, clean)
          raise ValidationError.new("#{current.name} already has #{MAX_DISKS} extra disks, which is the most Hot Dish will add") if list(current.id).size >= MAX_DISKS
          host = Service.host_for(current)
          reasons = Capacity.check(host, 0, 0_i64, size)
          raise CapacityError.new(reasons) unless reasons.empty?
          refuse_snapshots!(host, current, "add a disk")
          attach = host.add_data_disk(current.name, HostTypes::DataDisk.new(clean, size))
          Hotdish.db.writer.exec(
            "INSERT INTO vm_disks (vm_id, name, target, size_gb, pending_start) VALUES (?, ?, ?, ?, ?)",
            current.id, clean, attach.target, size, attach.live ? 0 : 1
          )
          Backups::ChainReset.mark(current.id, "extra disk added")
          Pending.refresh(current)
          disk = find?(current.id, clean).not_nil!
          Repo.publish_state(current.id)
          message = if attach.live
                      "Added #{clean} (#{size} GB). Inside #{current.name} it's #{disk.by_id}, and it usually shows up as #{disk.device} too."
                    else
                      "Added #{clean} (#{size} GB). #{current.name} is off or couldn't take a new disk while running, so the disk shows up the next time Hot Dish starts #{current.name}, as #{disk.by_id}."
                    end
          Outcome.new(disk, message)
        end
      end

      def self.grow(vm : VM, name : String, size_gb : Int64?, actor : Audit::Actor) : Outcome
        details = {"disk" => name, "size_gb" => size_gb.to_s}
        Service.guarded(vm, actor, "vm.disk_grow", details) do |current|
          refuse_moving!(current)
          disk = find?(current.id, name) || raise NotFoundError.new("#{current.name} has no disk called #{name}")
          size = check_size!(size_gb)
          raise ValidationError.new("disks can only grow. #{name} is #{disk.size_gb} GB, and #{size} GB would shrink it") if size < disk.size_gb
          raise ValidationError.new("#{name} is already #{size} GB") if size == disk.size_gb
          host = Service.host_for(current)
          reasons = Capacity.check(host, 0, 0_i64, size - disk.size_gb)
          raise CapacityError.new(reasons) unless reasons.empty?
          refuse_snapshots!(host, current, "grow a disk")
          live = host.grow_data_disk(current.name, HostTypes::DataDisk.new(name, size, disk.target))
          Hotdish.db.writer.exec("UPDATE vm_disks SET size_gb = ?, updated_at = unixepoch() WHERE id = ?", size, disk.id)
          Backups::ChainReset.mark(current.id, "extra disk grown")
          Repo.publish_state(current.id)
          grown = find?(current.id, name).not_nil!
          message = "#{name} is now #{size} GB."
          if disk.formatted
            message += " " + grow_filesystem(host, current, grown, live)
          else
            message += " Grow the filesystem on it from inside #{current.name}."
          end
          Outcome.new(grown, message)
        end
      end

      def self.remove(vm : VM, name : String, typed : String?, actor : Audit::Actor) : Nil
        details = {"disk" => name}
        Service.guarded(vm, actor, "vm.disk_remove", details) do |current|
          refuse_moving!(current)
          disk = find?(current.id, name) || raise NotFoundError.new("#{current.name} has no disk called #{name}")
          raise ValidationError.new("type #{name} to confirm removing the disk") unless typed.try(&.strip) == name
          host = Service.host_for(current)
          refuse_snapshots!(host, current, "remove a disk")
          release_mount(host, current, disk) if disk.formatted
          host.remove_data_disk(current.name, HostTypes::DataDisk.new(name, disk.size_gb, disk.target))
          Hotdish.db.writer.exec("DELETE FROM vm_disks WHERE id = ?", disk.id)
          Backups::ChainReset.mark(current.id, "extra disk removed")
          Pending.refresh(current)
          Repo.publish_state(current.id)
        end
      end

      def self.format(vm : VM, name : String, actor : Audit::Actor) : Outcome
        details = {"disk" => name}
        Service.guarded(vm, actor, "vm.disk_format", details) do |current|
          disk = find?(current.id, name) || raise NotFoundError.new("#{current.name} has no disk called #{name}")
          raise ValidationError.new("#{name} is already formatted") if disk.formatted
          format_refusal(current).try { |reason| raise ValidationError.new(reason) }
          host = Service.host_for(current)
          unless host.agent_ping(current.name)
            if GuestOs.iso?(current)
              raise Error.new("#{current.name} was installed from an ISO, so Hot Dish can only format a disk inside it through the guest agent, and the agent isn't answering. Install qemu-guest-agent inside #{current.name}, or format #{name} from inside it yourself")
            end
            raise Error.new("#{current.name} has to be running with its guest agent answering before Hot Dish can format #{name}")
          end
          result = host.exec(current.name, ["/bin/sh", "-c", format_script(name, filesystem_for(current))], timeout: 5.minutes)
          unless result.exit_code == 0
            raise Error.new("couldn't format #{name}: #{guest_reason(result)}")
          end
          Hotdish.db.writer.exec("UPDATE vm_disks SET formatted = 1, pending_start = 0, updated_at = unixepoch() WHERE id = ?", disk.id)
          Repo.publish_state(current.id)
          Outcome.new(find?(current.id, name).not_nil!, "Formatted #{name} and mounted it at #{DataDiskNames.mount_point(name)}. It mounts there on every boot.")
        end
      end

      def self.filesystem_for(vm : VM) : String
        profile = GuestOs.profile_for(vm)
        return AUTO unless profile
        XFS_FAMILIES.includes?(profile.family) ? "xfs" : "ext4"
      end

      def self.format_refusal(vm : VM) : String?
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

      def self.format_steps(name : String, filesystem : String = "ext4") : Array(String)
        made = case filesystem
               when AUTO  then "make an ext4 filesystem on it labeled #{name} (XFS if the VM has no ext4 tools)"
               when "xfs" then "make an XFS filesystem on it labeled #{name}"
               else            "make an ext4 filesystem on it labeled #{name}"
               end
        line = filesystem == AUTO ? "#{DataDiskNames.fstab_line(name)} (xfs and 0 0 for XFS)" : DataDiskNames.fstab_line(name, filesystem)
        [
          "check that #{DataDiskNames.by_id(name)} is empty, and stop if anything is on it",
          made,
          "create #{DataDiskNames.mount_point(name)}",
          "add this line to /etc/fstab: #{line}",
          "mount it at #{DataDiskNames.mount_point(name)}",
        ]
      end

      def self.format_script(name : String, filesystem : String = "ext4") : String
        raise ValidationError.new(DataDiskNames::RULES) unless DataDiskNames.valid?(name)
        raise ValidationError.new("extra disks can only be formatted as ext4 or xfs") unless {"ext4", "xfs", AUTO}.includes?(filesystem)
        device = DataDiskNames.by_id(name)
        mount = DataDiskNames.mount_point(name)
        pick = if filesystem == AUTO
                 <<-SH
                   if command -v mkfs.ext4 >/dev/null 2>&1; then fs=ext4; elif command -v mkfs.xfs >/dev/null 2>&1; then fs=xfs; else echo "the VM has neither mkfs.ext4 nor mkfs.xfs. Install e2fsprogs and try again" >&2; exit 7; fi
                   SH
               else
                 <<-SH
                   fs=#{filesystem}
                   if ! command -v mkfs.$fs >/dev/null 2>&1; then echo "mkfs.$fs isn't installed in the VM. Install #{filesystem == "xfs" ? "xfsprogs" : "e2fsprogs"} and try again" >&2; exit 7; fi
                   SH
               end
        <<-SH
          set -eu
          if [ "$(uname -s)" != Linux ]; then echo "Hot Dish only formats disks inside Linux" >&2; exit 8; fi
          dev=#{device}
          i=0
          while [ ! -b "$dev" ] && [ "$i" -lt 10 ]; do udevadm settle 2>/dev/null || true; sleep 1; i=$((i+1)); done
          if [ ! -b "$dev" ]; then echo "the disk still isn't visible inside the VM" >&2; exit 3; fi
          if blkid -p "$dev" >/dev/null 2>&1; then echo "the disk already has something on it, so Hot Dish left it alone" >&2; exit 4; fi
          if blkid -L #{name} >/dev/null 2>&1; then echo "another disk in the VM already has the label #{name}" >&2; exit 5; fi
          #{pick}
          if [ "$fs" = xfs ]; then mkfs.xfs -q -L #{name} "$dev"; pass=0; else mkfs.ext4 -q -L #{name} "$dev"; pass=2; fi
          mkdir -p #{mount}
          grep -q '^LABEL=#{name} ' /etc/fstab || echo "LABEL=#{name} #{mount} $fs defaults,nofail 0 $pass" >> /etc/fstab
          systemctl daemon-reload 2>/dev/null || true
          mount #{mount}
          SH
      end

      def self.grow_script(name : String) : String
        raise ValidationError.new(DataDiskNames::RULES) unless DataDiskNames.valid?(name)
        device = DataDiskNames.by_id(name)
        mount = DataDiskNames.mount_point(name)
        <<-SH
          set -eu
          dev=#{device}
          fs=$(blkid -o value -s TYPE "$dev" 2>/dev/null || true)
          case "$fs" in
            ext2|ext3|ext4) resize2fs "$dev" ;;
            xfs)
              if ! mountpoint -q #{mount}; then echo "#{mount} isn't mounted, and XFS only grows while mounted" >&2; exit 9; fi
              xfs_growfs #{mount} ;;
            btrfs)
              if ! mountpoint -q #{mount}; then echo "#{mount} isn't mounted, and btrfs only grows while mounted" >&2; exit 9; fi
              btrfs filesystem resize max #{mount} ;;
            *) echo "Hot Dish doesn't know how to grow a ${fs:-blank} filesystem" >&2; exit 10 ;;
          esac
          SH
      end

      def self.manual_grow(vm : VM, disk : Disk) : String
        case filesystem_for(vm)
        when "xfs" then "sudo xfs_growfs #{disk.mount_point}"
        when AUTO  then "sudo resize2fs #{disk.by_id} (or sudo xfs_growfs #{disk.mount_point} for XFS)"
        else            "sudo resize2fs #{disk.by_id}"
        end
      end

      def self.release_script(name : String) : String
        raise ValidationError.new(DataDiskNames::RULES) unless DataDiskNames.valid?(name)
        mount = DataDiskNames.mount_point(name)
        <<-SH
          set -u
          if mountpoint -q #{mount}; then umount #{mount} || { echo "#{mount} is in use" >&2; exit 6; }; fi
          sed -i '\\#^LABEL=#{name} #{mount} #d' /etc/fstab
          systemctl daemon-reload 2>/dev/null || true
          rmdir #{mount} 2>/dev/null || true
          SH
      end

      private def self.grow_filesystem(host : Host, vm : VM, disk : Disk, live : Bool) : String
        manual = manual_grow(vm, disk)
        unless live && host.agent_ping(vm.name)
          return "To grow the filesystem, run #{manual} inside #{vm.name} after it starts."
        end
        result = host.exec(vm.name, ["/bin/sh", "-c", grow_script(disk.name)], timeout: 5.minutes)
        if result.exit_code == 0
          "The filesystem at #{disk.mount_point} grew with it."
        else
          "Couldn't grow the filesystem (#{guest_reason(result)}). Run #{manual} inside #{vm.name}."
        end
      rescue error : Host::Error
        "Couldn't grow the filesystem (#{error.message}). Run #{manual} inside #{vm.name}."
      end

      private def self.release_mount(host : Host, vm : VM, disk : Disk) : Nil
        info = host.domain(vm.name)
        return unless info && info.state.up? && host.agent_ping(vm.name)
        result = host.exec(vm.name, ["/bin/sh", "-c", release_script(disk.name)], timeout: 1.minute)
        return if result.exit_code == 0
        raise Error.new("couldn't unmount #{disk.name} inside #{vm.name}: #{guest_reason(result)}. Stop whatever is using #{disk.mount_point}, or shut #{vm.name} down, and try again")
      end

      private def self.guest_reason(result : HostTypes::ExecResult) : String
        text = result.stderr.strip.presence || result.stdout.strip.presence || "exit code #{result.exit_code}"
        text.lines.last? || text
      end

      private def self.check_size!(size_gb : Int64?) : Int64
        size = size_gb || raise ValidationError.new("give the disk a size, like 50G")
        raise ValidationError.new("disks run from 1 to #{MAX_SIZE_GB} GB") unless size >= 1 && size <= MAX_SIZE_GB
        size
      end

      private def self.refuse_snapshots!(host : Host, vm : VM, what : String) : Nil
        snapshots = begin
          host.list_snapshots(vm.name)
        rescue Host::Error
          [] of HostTypes::SnapshotInfo
        end
        raise Error.new("delete #{vm.name}'s snapshots first, then #{what}") unless snapshots.empty?
      end

      private def self.row(rs : DB::ResultSet) : Disk
        Disk.new(rs.read(Int64), rs.read(Int64), rs.read(String), rs.read(String), rs.read(Int64), rs.read(Int64) == 1, rs.read(Int64) == 1, rs.read(Int64))
      end
    end
  end
end
