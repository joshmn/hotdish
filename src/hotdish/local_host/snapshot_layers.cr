module Hotdish
  class LocalHost < Host
    class SnapshotLayers
      def initialize(@host : LocalHost)
      end

      def create_overlay(backing : String, path : String) : Nil
        format = Parsers::ImageInfo.format(Shell.run!("qemu-img", ["info", "--force-share", "--output=json", backing], timeout: IMAGE_TIMEOUT).stdout)
        Shell.run!("qemu-img", ["create", "-f", OVERLAY_FORMAT, "-b", backing, "-F", format, path], timeout: IMAGE_TIMEOUT)
      end

      def repoint_disk(name : String, target : String, path : String) : Nil
        xml = Virsh.run!(["dumpxml", "--inactive", name], timeout: Virsh::QUICK).stdout
        return if Parsers::DiskXml.source(xml, target) == path && !Parsers::DiskXml.backing?(xml, target)
        updated = Parsers::DiskXml.with_source(xml, target, path) || raise Error.new("#{name} has no disk #{target} to point at #{path}")
        Virsh.run!(["define", "/dev/stdin"], input: updated, timeout: Virsh::QUICK)
      end

      def remove_overlay(path : String, base : String) : Nil
        unless path.starts_with?("#{base}.")
          Log.warn { "leaving #{path} alone, it isn't next to #{base}" }
          return
        end
        File.delete?(path)
        @host.disk_inventory.invalidate(path)
      end
    end
  end
end
