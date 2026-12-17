module Hotdish
  module CLI
    class VmOutput
      def exec_exit_code(response : JSON::Any, raw : Bool) : Int32
        code = (response["exit_code"]?.try(&.as_i?) || 0).clamp(0, 255)
        return code unless response["timed_out"]?.try(&.as_bool?)
        STDERR.puts "the command ran out of time and was stopped" unless raw
        code == 0 ? 124 : code
      end

      def disks_text(name : String, json : JSON::Any) : String
        disks = json["disks"]?.try(&.as_a?) || [] of JSON::Any
        return "#{name} has no extra disks" if disks.empty?
        lines = ["extra disks on #{name}"]
        disks.each do |disk|
          where = if disk["waiting_for_start"]?.try(&.as_bool?)
                    "appears after the next start"
                  elsif mount = disk["mount_point"]?.try(&.as_s?)
                    "mounted at #{mount}"
                  else
                    "not formatted by hot dish yet"
                  end
          lines << "#{disk["name"]} #{disk["size_gb"]} GB, #{disk["by_id"]}, #{where}"
        end
        lines.join('\n')
      end

      def rescue_text(name : String, json : JSON::Any) : String
        info = json["rescue"]? || json
        return "#{name} isn't in rescue mode\nto boot it into rescue mode, run: hotdish vm rescue enter #{name} --stop" unless info["active"]?.try(&.as_bool?)
        phase = info["phase"]?.try(&.as_s?) || "unknown"
        lines = ["#{name} is in rescue mode (#{phase})"]
        info["error"]?.try(&.as_s?).try { |error| lines << "last problem: #{error}" }
        if phase == "ready"
          user = info["username"]?.try(&.as_s?) || "ubuntu"
          password = info["password"]?.try(&.as_s?) || "-"
          disk = info["disk"]?.try(&.as_s?) || "/dev/vdb"
          mount = info["mount"]?.try(&.as_s?) || info["partition"]?.try(&.as_s?).try { |partition| "sudo mount #{partition} /mnt" }
          lines << "open the console with hotdish vm console #{name} and log in as #{user}, password #{password}"
          if mount
            lines << "#{name}'s own disk shows up as #{disk}. check it with lsblk -f #{disk}, then mount it with: #{mount}"
          else
            lines << "#{name}'s own disk shows up as #{disk}. run lsblk -f #{disk} to find the partition with its system on it, then mount that on /mnt"
          end
          lines << "make your fixes, then unmount with: sudo umount -R /mnt"
        end
        lines << "when you're done, run: hotdish vm rescue leave #{name}"
        lines.join('\n')
      end
    end
  end
end
