require "../errors"
require "../../data_disk_names"

module Hotdish
  module VMs
    module GuestScripts
      module DiskGrow
        def self.build(name : String) : String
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
      end
    end
  end
end
