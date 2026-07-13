require "json"
require "./backups"

module Hotdish
  module Backups
    module QemuImg
      record Info, format : String, virtual_size : Int64, actual_size : Int64?, backing_file : String?

      def self.info(path : String) : Info
        result = Shell.run!(Tools.qemu_img, ["info", "--output=json", path], timeout: 120.seconds)
        json = JSON.parse(result.stdout)
        backing = json["full-backing-filename"]?.try(&.as_s?) || json["backing-filename"]?.try(&.as_s?)
        Info.new(json["format"].as_s, json["virtual-size"].as_i64, json["actual-size"]?.try(&.as_i64?), backing)
      rescue ex : JSON::ParseException | KeyError | TypeCastError
        raise Error.new("couldn't read #{path} as a disk image: #{ex.message}")
      end

      def self.detach(path : String) : Nil
        Shell.run!(Tools.qemu_img, ["rebase", "-u", "-f", "qcow2", "-b", "", path], timeout: 5.minutes)
      end

      def self.stack(path : String, below : String) : Nil
        Shell.run!(Tools.qemu_img, ["rebase", "-u", "-f", "qcow2", "-F", "qcow2", "-b", below, path], timeout: 5.minutes)
      end

      def self.commit(path : String) : Nil
        Shell.run!(Tools.qemu_img, ["commit", "-q", "-d", "-f", "qcow2", path], timeout: 6.hours)
      end

      def self.check(path : String) : Nil
        result = Shell.run(Tools.qemu_img, ["check", "-q", "-f", "qcow2", path], timeout: 30.minutes)
        return if result.success?
        detail = result.stderr.strip.presence || result.stdout.strip.presence || "no output"
        raise Error.new("the rebuilt disk didn't pass qemu-img check: #{detail.lines.last(3).join(" ")}")
      end

      def self.verify_qcow2(path : String, expected_virtual : Int64?) : Info
        info = self.info(path)
        raise Error.new("the restored disk is #{info.format}, not qcow2") unless info.format == "qcow2"
        if backing = info.backing_file
          raise Error.new("the restored disk depends on a backing file (#{backing}), so it isn't safe to use")
        end
        if expected_virtual && info.virtual_size != expected_virtual
          raise Error.new("the restored disk is #{info.virtual_size} bytes but the backup recorded #{expected_virtual}")
        end
        info
      end
    end
  end
end
