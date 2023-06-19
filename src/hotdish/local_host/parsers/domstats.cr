require "../../host"

module Hotdish
  class LocalHost < Host
    module Parsers
      module Domstats
        record Sample,
          name : String,
          state : Int32?,
          cpu_time_ns : Int64?,
          vcpus : Int32,
          memory_kb : Int64?,
          balloon_available_kb : Int64?,
          balloon_unused_kb : Int64?,
          balloon_usable_kb : Int64?,
          balloon_rss_kb : Int64?,
          disk_read_bytes : Int64,
          disk_write_bytes : Int64,
          net_rx_bytes : Int64,
          net_tx_bytes : Int64 do
          def domain_state : HostTypes::DomainState
            case state
            when 1 then HostTypes::DomainState::Running
            when 2 then HostTypes::DomainState::Blocked
            when 3 then HostTypes::DomainState::Paused
            when 4 then HostTypes::DomainState::Shutdown
            when 5 then HostTypes::DomainState::ShutOff
            when 6 then HostTypes::DomainState::Crashed
            when 7 then HostTypes::DomainState::Suspended
            else        HostTypes::DomainState::Unknown
            end
          end

          def memory_used_kb : Int64?
            available = balloon_available_kb
            if available
              reclaimable = balloon_usable_kb || balloon_unused_kb
              return available - reclaimable if reclaimable && available >= reclaimable
            end
            balloon_rss_kb
          end
        end

        def self.parse(text : String) : Array(Sample)
          groups = [] of {String, Hash(String, String)}
          text.each_line do |line|
            if match = line.match(/\ADomain: '(.*)'\s*\z/)
              groups << {match[1], {} of String => String}
            elsif current = groups.last?
              key, separator, value = line.strip.partition("=")
              current[1][key] = value unless separator.empty?
            end
          end
          groups.map { |name, fields| build(name, fields) }
        end

        private def self.build(name : String, fields : Hash(String, String)) : Sample
          Sample.new(
            name: name,
            state: fields["state.state"]?.try(&.to_i?),
            cpu_time_ns: int(fields, "cpu.time"),
            vcpus: fields["vcpu.current"]?.try(&.to_i?) || 0,
            memory_kb: int(fields, "balloon.current"),
            balloon_available_kb: int(fields, "balloon.available"),
            balloon_unused_kb: int(fields, "balloon.unused"),
            balloon_usable_kb: int(fields, "balloon.usable"),
            balloon_rss_kb: int(fields, "balloon.rss"),
            disk_read_bytes: sum(fields, /\Ablock\.\d+\.rd\.bytes\z/),
            disk_write_bytes: sum(fields, /\Ablock\.\d+\.wr\.bytes\z/),
            net_rx_bytes: sum(fields, /\Anet\.\d+\.rx\.bytes\z/),
            net_tx_bytes: sum(fields, /\Anet\.\d+\.tx\.bytes\z/)
          )
        end

        private def self.int(fields : Hash(String, String), key : String) : Int64?
          fields[key]?.try(&.to_i64?)
        end

        private def self.sum(fields : Hash(String, String), pattern : Regex) : Int64
          fields.sum(0_i64) { |key, value| pattern.matches?(key) ? (value.to_i64? || 0_i64) : 0_i64 }
        end
      end
    end
  end
end
