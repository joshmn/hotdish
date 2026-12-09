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
  end
end
