module Hotdish
  class LocalHost < Host
    class MoveInfo
      def move_info : HostTypes::MoveInfo
        HostTypes::MoveInfo.new(move_tailscale_address, move_addresses, move_free_bytes)
      end

      def move_free_bytes : Int64
        Dir.mkdir_p(Paths.disks)
        Backups::Disk.free_bytes(Paths.disks)
      rescue error : Backups::Error | Shell::Error | File::Error
        Log.warn { "couldn't read free space for #{Paths.disks}: #{error.message}" }
        0_i64
      end

      private def move_tailscale_address : String?
        result = Shell.run("ip", ["-4", "-o", "addr", "show", "dev", "tailscale0"], timeout: 5.seconds)
        return nil unless result.success?
        result.stdout.match(/inet (\d+\.\d+\.\d+\.\d+)/).try(&.[1])
      end

      private def move_addresses : Array(String)
        found = [] of String
        route = Shell.run("ip", ["-4", "-o", "route", "get", "1.1.1.1"], timeout: 5.seconds)
        if route.success?
          route.stdout.match(/\bsrc (\d+\.\d+\.\d+\.\d+)/).try { |match| found << match[1] }
        end
        listed = Shell.run("ip", ["-4", "-o", "addr", "show", "scope", "global"], timeout: 5.seconds)
        if listed.success?
          listed.stdout.each_line do |line|
            parts = line.split
            next unless parts.size > 3
            link = parts[1]
            next if MOVE_SKIP_LINKS.any? { |prefix| link.starts_with?(prefix) }
            address = line.match(/\binet (\d+\.\d+\.\d+\.\d+)/).try(&.[1]) || next
            next if address.starts_with?("100.") && (64..127).includes?(address.split('.')[1].to_i)
            found << address
          end
        end
        found.uniq
      end
    end
  end
end
