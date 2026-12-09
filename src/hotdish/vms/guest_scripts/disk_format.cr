require "../errors"
require "../../data_disk_names"

module Hotdish
  module VMs
    module GuestScripts
      module DiskFormat
        AUTO_FILESYSTEM = <<-'SH'
          if command -v mkfs.ext4 >/dev/null 2>&1; then fs=ext4; elif command -v mkfs.xfs >/dev/null 2>&1; then fs=xfs; else echo "the VM has neither mkfs.ext4 nor mkfs.xfs. Install e2fsprogs and try again" >&2; exit 7; fi
          SH

        def self.build(name : String, filesystem : String = "ext4") : String
          raise ValidationError.new(DataDiskNames::RULES) unless DataDiskNames.valid?(name)
          raise ValidationError.new("extra disks can only be formatted as ext4 or xfs") unless {"ext4", "xfs", "auto"}.includes?(filesystem)
          device = DataDiskNames.by_id(name)
          mount = DataDiskNames.mount_point(name)
          pick = if filesystem == "auto"
                   AUTO_FILESYSTEM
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
      end
    end
  end
end
