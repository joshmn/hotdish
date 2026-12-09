require "../errors"
require "../../data_disk_names"

module Hotdish
  module VMs
    module GuestScripts
      module DiskRelease
        def self.build(name : String) : String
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
      end
    end
  end
end
