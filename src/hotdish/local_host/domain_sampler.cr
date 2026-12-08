require "../host"
require "./parsers/domstats"

module Hotdish
  class LocalHost < Host
    class DomainSampler
      record Previous, at : Time::Instant, cpu_time_ns : Int64?, disk_read : Int64, disk_write : Int64, net_rx : Int64, net_tx : Int64

      def initialize
        @mutex = Mutex.new
        @previous = {} of String => Previous
      end

      def sample(text : String, at : Time::Instant = Time.instant, now : Time = Time.utc) : Array(HostTypes::DomainStats)
        samples = Parsers::Domstats.parse(text)
        @mutex.synchronize do
          current = {} of String => Previous
          stats = samples.map do |sample|
            previous = @previous[sample.name]?
            current[sample.name] = Previous.new(at, sample.cpu_time_ns, sample.disk_read_bytes, sample.disk_write_bytes, sample.net_rx_bytes, sample.net_tx_bytes)
            build(sample, previous, at, now)
          end
          @previous = current
          stats
        end
      end

      private def build(sample : Parsers::Domstats::Sample, previous : Previous?, at : Time::Instant, now : Time) : HostTypes::DomainStats
        elapsed = previous ? (at - previous.at).total_seconds : 0.0
        HostTypes::DomainStats.new(
          ts: now.to_unix,
          name: sample.name,
          state: sample.domain_state,
          cpu_percent: cpu_percent(sample, previous, elapsed),
          vcpus: sample.vcpus,
          memory_total_kb: sample.memory_kb || 0_i64,
          memory_used_kb: sample.memory_used_kb,
          disk_read_bps: rate(previous.try(&.disk_read), sample.disk_read_bytes, elapsed),
          disk_write_bps: rate(previous.try(&.disk_write), sample.disk_write_bytes, elapsed),
          net_rx_bps: rate(previous.try(&.net_rx), sample.net_rx_bytes, elapsed),
          net_tx_bps: rate(previous.try(&.net_tx), sample.net_tx_bytes, elapsed),
          memory_rss_kb: sample.balloon_rss_kb
        )
      end

      private def cpu_percent(sample : Parsers::Domstats::Sample, previous : Previous?, elapsed : Float64) : Float64
        return 0.0 unless previous && elapsed > 0 && sample.vcpus > 0
        before = previous.cpu_time_ns
        after = sample.cpu_time_ns
        return 0.0 unless before && after && after >= before
        percent = (after - before) / (elapsed * 1_000_000_000.0) / sample.vcpus * 100.0
        percent.clamp(0.0, 100.0).round(1)
      end

      private def rate(before : Int64?, after : Int64, elapsed : Float64) : Int64
        return 0_i64 unless before && elapsed > 0 && after >= before
        ((after - before) / elapsed).to_i64
      end
    end
  end
end
