module Hotdish
  module Remote
    class LiveStats
      getter latest_at : Int64 = 0_i64
      @latest_host : HostTypes::HostStats? = nil
      @latest_domains = [] of HostTypes::DomainStats

      def initialize(@mutex : Mutex)
      end

      def update_live(sample : Protocol::MetricLive, clock : Proc(Int64)) : Nil
        @mutex.synchronize do
          @latest_host = sample.host
          @latest_domains = sample.domains
          @latest_at = clock.call
        end
      end

      def host_stats(clock : Proc(Int64)) : HostTypes::HostStats?
        @mutex.synchronize { @latest_host if clock.call - @latest_at <= RemoteHost.stats_fresh }
      end

      def domain_stats(clock : Proc(Int64)) : Array(HostTypes::DomainStats)?
        @mutex.synchronize { @latest_domains if @latest_host && clock.call - @latest_at <= RemoteHost.stats_fresh }
      end
    end
  end
end
