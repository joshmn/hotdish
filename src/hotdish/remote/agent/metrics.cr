require "../remote"
require "../protocol"

module Hotdish
  module Remote
    module Agent
      class Aggregator
        class Series
          property sum : Float64 = 0.0
          property max : Float64 = 0.0
          property count : Int32 = 0

          def add(value : Float64) : Nil
            @max = value if @count == 0 || value > @max
            @sum += value
            @count += 1
          end

          def value : Protocol::MetricValue
            Protocol::MetricValue.new((@sum / {@count, 1}.max).round(2), @max.round(2))
          end
        end

        getter minute : Int64? = nil

        @series = {} of String => Hash(String, Series)

        def add(sample : Protocol::MetricLive) : Protocol::MetricMinute?
          bucket = sample.ts // 60 * 60
          flushed = nil
          if (current = @minute) && bucket != current
            flushed = flush
          end
          @minute = bucket
          sample.host.try { |stats| add_host(stats) }
          sample.domains.each { |domain| add_domain(domain) }
          flushed
        end

        def flush : Protocol::MetricMinute?
          current = @minute
          return nil unless current
          result = Protocol::MetricMinute.new(current, @series.transform_values { |metrics| metrics.transform_values(&.value) })
          @series.clear
          @minute = nil
          result.series.empty? ? nil : result
        end

        private def push(subject : String, metric : String, value : Float64) : Nil
          bucket = (@series[subject] ||= {} of String => Series)
          (bucket[metric] ||= Series.new).add(value)
        end

        private def add_host(stats : HostTypes::HostStats) : Nil
          others = stats.network.reject { |net| net.interface == "lo" }
          push("host", "cpu", stats.cpu_percent)
          push("host", "mem", stats.memory_percent)
          push("host", "load1", stats.load1)
          push("host", "disk_read", stats.disk_read_bps.to_f)
          push("host", "disk_write", stats.disk_write_bps.to_f)
          push("host", "net_rx", others.sum(&.rx_bps).to_f)
          push("host", "net_tx", others.sum(&.tx_bps).to_f)
        end

        private def add_domain(domain : HostTypes::DomainStats) : Nil
          subject = "vm:#{domain.name}"
          push(subject, "cpu", domain.cpu_percent)
          push(subject, "disk_read", domain.disk_read_bps.to_f)
          push(subject, "disk_write", domain.disk_write_bps.to_f)
          push(subject, "net_rx", domain.net_rx_bps.to_f)
          push(subject, "net_tx", domain.net_tx_bps.to_f)
          used = domain.memory_used_kb
          push(subject, "mem", (used * 100.0 / domain.memory_total_kb).round(1)) if used && domain.memory_total_kb > 0
        end
      end

      class Sampler
        INTERVAL = Checkins::SAMPLE_DEFAULT.seconds

        getter aggregator = Aggregator.new

        def initialize(@host : Host, @emit_live : Proc(Protocol::MetricLive, Nil), @emit_minute : Proc(Protocol::MetricMinute, Nil), @inspect : Proc(HostTypes::HostStats, Nil) = ->(_stats : HostTypes::HostStats) { }, @interval : Proc(Time::Span) = -> { INTERVAL })
        end

        def tick(now : Int64 = Remote.now) : Nil
          stats = @host.host_stats
          domains = begin
            @host.domain_stats
          rescue error : Host::Error
            [] of HostTypes::DomainStats
          end
          sample = Protocol::MetricLive.new(stats, domains, now)
          @emit_live.call(sample)
          @aggregator.add(sample).try { |minute| @emit_minute.call(minute) }
          @inspect.call(stats)
        end

        def start : Nil
          Runtime.every(@interval, "remote-agent-sampler") { tick }
        end
      end
    end
  end
end
