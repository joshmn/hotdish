module Hotdish
  module VMs
    module Move
      class Summary
        def layers_words(data_disks : Array(String), snapshots : Array(String)) : String
          parts = [] of String
          parts << "extra disks (#{data_disks.join(", ")})" unless data_disks.empty?
          parts << "#{snapshots.size} #{snapshots.size == 1 ? "snapshot" : "snapshots"}" unless snapshots.empty?
          parts.join(" and ")
        end

        def reach_advice(source : String, target : String) : String
          "Put both hosts on Tailscale, or let #{source} reach #{target} on TCP port #{Move.port}. If #{target}'s host firewall is on, add #{source}'s address and #{Move.port} to Also allow these in #{target}'s hardening choices, like 203.0.113.4 #{Move.port}."
        end

        def human_bytes(value : Int) : String
          ByteSize.new(value, 4).transfer
        end

        def rate_words(rate : Int64) : String
          megabits = rate * 8 / 1_000_000.0
          megabits >= 1000 ? "#{(megabits / 1000).round(1)} Gbit/s" : "#{megabits.round(megabits < 10 ? 1 : 0)} Mbit/s"
        end

        def minutes_words(seconds : Int64) : String
          return "under a minute" if seconds < 60
          minutes = (seconds / 60.0).ceil.to_i64
          return "about #{minutes} minute#{minutes == 1 ? "" : "s"}" if minutes < 120
          hours = (minutes / 60.0).round(1)
          "about #{hours} hours"
        end

        def leftover_message(name : String, source : String, reason : String?) : String
          "#{name} runs on its new host, but its old copy on #{source} couldn't be removed (#{reason}). The old copy is switched off. On #{source}, run: virsh undefine #{name} --nvram --snapshots-metadata, then delete #{name}.qcow2 and any files starting with #{name}.qcow2. or #{name}_ from /var/lib/hotdish/host/disks"
        end
      end
    end
  end
end
