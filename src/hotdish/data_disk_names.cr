module Hotdish
  module DataDiskNames
    PATTERN = /\A[a-z][a-z0-9]{0,11}\z/
    RULES   = "disk names are 1 to 12 lowercase letters and numbers, and start with a letter"

    def self.valid?(name : String) : Bool
      PATTERN.matches?(name)
    end

    def self.by_id(name : String) : String
      "/dev/disk/by-id/virtio-#{name}"
    end

    def self.mount_point(name : String) : String
      "/mnt/#{name}"
    end

    def self.fstab_line(name : String, filesystem : String = "ext4") : String
      "LABEL=#{name} #{mount_point(name)} #{filesystem} defaults,nofail 0 #{filesystem == "ext4" ? 2 : 0}"
    end

    def self.remount_script(name : String) : String
      raise ArgumentError.new(RULES) unless valid?(name)
      mount = mount_point(name)
      <<-SH
        dev=#{by_id(name)}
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
