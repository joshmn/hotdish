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
