module Hotdish
  class LocalHost < Host
    class MoveStaging
      def move_name!(name : String, file : String) : Nil
        unless DiskOwner::FILE_NAME.match(file).try(&.[1]) == name && File.basename(file) == file
          raise Error.new("#{file} isn't a file name #{name}'s disks can have, refusing it")
        end
      end

      def check_move_name!(name : String) : Nil
        raise Error.new("#{name} isn't a valid VM name") unless CloudInit::NAME_PATTERN.matches?(name)
      end

      def move_image_info(path : String, shared : Bool) : {String, Int64, String?}
        args = ["info", "--output=json"]
        args << "-U" if shared
        args << path
        result = Shell.run("qemu-img", args, timeout: 2.minutes)
        raise Error.new("couldn't read #{path}: #{result.stderr.strip.lines.last? || "exit #{result.exit_code}"}") unless result.success?
        json = JSON.parse(result.stdout)
        backing = json["full-backing-filename"]?.try(&.as_s?) || json["backing-filename"]?.try(&.as_s?)
        {json["format"].as_s, json["virtual-size"].as_i64, backing}
      rescue error : JSON::ParseException | KeyError | TypeCastError
        raise Error.new("couldn't read #{path} as a disk image: #{error.message}")
      end
    end
  end
end
