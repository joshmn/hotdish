require "../../host"

module Hotdish
  class LocalHost < Host
    module Parsers
      module Df
        IGNORED_TYPES = Set{"tmpfs", "devtmpfs", "overlay", "squashfs", "ramfs", "efivarfs", "iso9660", "proc", "sysfs", "cgroup2", "nsfs", "devpts", "fuse.lxcfs", "virtiofs", "fuse.portal", "fuse.gvfsd-fuse"}

        def self.parse(text : String) : Array(HostTypes::DiskUsage)
          seen = Set(String).new
          usages = [] of HostTypes::DiskUsage
          text.each_line do |line|
            fields = line.split
            next unless fields.size >= 5
            source, type, total, used = fields[0], fields[1], fields[2].to_i64?, fields[3].to_i64?
            next unless total && used
            next if IGNORED_TYPES.includes?(type)
            next unless source.starts_with?("/") || type == "zfs"
            next if seen.includes?(source)
            seen << source
            usages << HostTypes::DiskUsage.new(fields[4..].join(" "), source, total, used)
          end
          usages
        end

        def self.sizes(text : String) : {Int64, Int64}?
          fields = text.lines.last?.try(&.split)
          return unless fields && fields.size >= 2
          total = fields[0].to_i64?
          avail = fields[1].to_i64?
          return unless total && avail
          {total, avail}
        end
      end
    end
  end
end
