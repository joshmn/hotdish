module Hotdish
  module Monitoring
    class ObservedHosts
      FRESH_SECONDS = 30_i64
      SAMPLE_SLOP   =  4_i64

      record Entry, host : Host, stats : HostTypes::HostStats

      getter entries : Array(Entry)
      getter scope : Set(Int64)

      def initialize(now : Int64)
        fresh = ObservedHosts.fresh_seconds
        @entries = Hosts.all.compact_map do |host|
          latest = Monitoring.store.latest_host(host.id)
          next unless latest && now - latest.received_at <= fresh
          Entry.new(host, latest.stats)
        end
        @scope = @entries.map(&.host.id).to_set
      end

      def self.fresh_seconds : Int64
        {FRESH_SECONDS, Checkins.sample_seconds.to_i64 * 3}.max
      end

      def self.sample_slop : Int64
        {SAMPLE_SLOP, Checkins.sample_seconds.to_i64 + 2}.max
      end
    end
  end
end
