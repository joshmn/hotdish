require "../../data_disk_names"

module Hotdish
  module VMs
    module GuestScripts
      module DiskRemount
        def self.build(name : String) : String
          raise ArgumentError.new(DataDiskNames::RULES) unless DataDiskNames.valid?(name)
          mount = DataDiskNames.mount_point(name)
          <<-SH
            dev=#{DataDiskNames.by_id(name)}
            i=0
            while [ ! -b "$dev" ] && [ "$i" -lt 30 ]; do udevadm settle 2>/dev/null || true; sleep 1; i=$((i+1)); done
            [ -b "$dev" ] || exit 0
            fs=$(blkid -o value -s TYPE "$dev" 2>/dev/null || true)
            [ -n "$fs" ] || exit 0
            pass=0
            [ "$fs" = ext4 ] && pass=2
            mkdir -p #{mount}
            grep -q '^LABEL=#{name} ' /etc/fstab || echo "LABEL=#{name} #{mount} $fs defaults,nofail 0 $pass" >> /etc/fstab
            systemctl daemon-reload 2>/dev/null || true
            mountpoint -q #{mount} || mount #{mount} || true
            exit 0
            SH
        end
      end
    end
  end
end
