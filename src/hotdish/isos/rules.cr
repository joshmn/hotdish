require "uri"
require "../paths"

module Hotdish
  module IsoRules
    class Refused < Exception
    end

    DEFAULT_FOLDER = "/var/lib/hotdish/isos"
    FOLDER_PATTERN = /\A(?:\/[A-Za-z0-9_+@:,-][A-Za-z0-9._+@:,-]*)+\z/
    NAME_PATTERN   = /\A[A-Za-z0-9][A-Za-z0-9._+-]{0,199}\.iso\z/
    UPLOAD_PATTERN = /\A[a-f0-9]{32}\z/
    MAX_BYTES      = 32_i64 * 1024 * 1024 * 1024
    CHUNK_BYTES    = 4 * 1024 * 1024
    NAME_RULES     = "ISO names use letters, numbers, dots, dashes, underscores and plus signs, start with a letter or number and end in .iso"

    TOO_BROAD = %w(/var /var/lib /srv /mnt /opt /media /var/lib/libvirt /var/lib/hotdish)

    INSTALLED_PATHS = %w(/var/lib/hotdish/controller /var/lib/hotdish/host /var/lib/hotdish/rollback /etc/hotdish /usr/local/lib/hotdish)

    SYSTEM_PATHS = %w(
      /bin /boot /dev /etc /lib /lib32 /lib64 /libx32 /proc /root /run /sbin /snap /sys /usr /tmp /home
      /var/tmp /var/log /var/cache /var/spool /var/mail /var/backups /var/lib/apt /var/lib/dpkg /var/lib/systemd
      /var/lib/libvirt/qemu /var/lib/libvirt/dnsmasq /var/lib/libvirt/swtpm /var/lib/tailscale /var/lib/snapd /lost+found
    )

    def self.internal_paths : Array(String)
      ([Paths.controller, Paths.host, Paths.etc, File.dirname(Paths.helper), File.join(Paths.root, "rollback")] + INSTALLED_PATHS).uniq
    end

    class_property system_paths : Array(String) = SYSTEM_PATHS.dup

    def self.forbidden_roots : Array(String)
      system_paths + internal_paths
    end

    def self.check_folder!(raw : String) : String
      folder = raw.strip
      raise Refused.new("the ISO folder has to be a full path starting with /") unless folder.starts_with?('/')
      raise Refused.new("the ISO folder can't contain control characters") if folder.each_char.any? { |char| char.ord < 32 || char.ord == 127 }
      raise Refused.new("the ISO folder path is too long") if folder.bytesize > 512
      folder = folder.rstrip('/') if folder.size > 1
      parts = folder.split('/', remove_empty: false)[1..]
      raise Refused.new("the ISO folder can't be /") if folder == "/"
      raise Refused.new("the ISO folder can't contain empty parts, . or ..") if parts.any? { |part| part.empty? || part == "." || part == ".." }
      raise Refused.new("the ISO folder has to be a full path made of letters, numbers and . _ + @ : , - with no spaces") unless FOLDER_PATTERN.matches?(folder)
      if root = forbidden_roots.find { |candidate| folder == candidate || folder.starts_with?("#{candidate}/") }
        raise Refused.new("#{folder} is inside #{root}, which is a system or Hot Dish folder. Pick a folder of its own, like #{DEFAULT_FOLDER}")
      end
      if folder == Paths.root || TOO_BROAD.includes?(folder)
        raise Refused.new("#{folder} is too broad. Pick a folder of its own, like #{DEFAULT_FOLDER}")
      end
      folder
    end

    def self.check_name!(raw : String) : String
      name = raw.strip
      raise Refused.new(NAME_RULES) unless NAME_PATTERN.matches?(name)
      raise Refused.new(NAME_RULES) if name.includes?("..")
      name
    end

    def self.check_upload_id!(raw : String) : String
      raise Refused.new("that upload id isn't valid") unless UPLOAD_PATTERN.matches?(raw)
      raw
    end

    def self.name_from_url(url : String) : String
      path = URI.parse(url).path
      base = URI.decode(File.basename(path))
      cleaned = base.gsub(/[^A-Za-z0-9._+-]/, "-").lstrip("-._+").gsub(/\.{2,}/, ".")
      stem = cleaned.sub(/\.iso\z/i, "")
      stem.empty? ? "" : "#{stem[0, 196]}.iso"
    rescue URI::Error
      ""
    end

    def self.real_folder!(folder : String) : String
      checked = check_folder!(folder)
      walk = ""
      checked.split('/')[1..].each do |part|
        walk = "#{walk}/#{part}"
        info = File.info?(walk, follow_symlinks: false)
        raise Refused.new("#{checked} doesn't exist on this host yet") unless info
        raise Refused.new("#{walk} is a symlink, and the ISO folder can't go through one") if info.symlink?
        raise Refused.new("#{walk} isn't a folder") unless info.directory?
      end
      real = File.realpath(checked)
      raise Refused.new("#{checked} resolves to #{real}, and the ISO folder has to be a real path") unless real == checked
      checked
    rescue error : File::Error
      raise Refused.new("couldn't read #{folder}: #{error.message}")
    end

    def self.file!(folder : String, name : String) : String
      real = real_folder!(folder)
      checked = check_name!(name)
      path = File.join(real, checked)
      info = File.info?(path, follow_symlinks: false) || raise Refused.new("there's no ISO called #{checked} in #{real}")
      raise Refused.new("#{checked} is a symlink, and Hot Dish only uses real files in the ISO folder") if info.symlink?
      raise Refused.new("#{checked} isn't a regular file") unless info.file?
      raise Refused.new("#{checked} has more than one hard link, and Hot Dish only uses plain files") if hard_links(path) > 1
      path
    end

    private def self.hard_links(path : String) : UInt64
      stat = uninitialized LibC::Stat
      return 1_u64 unless LibC.lstat(path, pointerof(stat)) == 0
      stat.st_nlink.to_u64
    end
  end
end
