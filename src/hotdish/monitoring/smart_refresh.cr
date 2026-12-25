module Hotdish
  module Monitoring
    class SmartRefresh
      SMART_REFRESH = 3600_i64
      SMART_RETRY   =  300_i64
      SMART_TIMEOUT = 30.seconds

      def initialize(@host : Host, @now : Int64 = Monitoring.now_unix)
      end

      def self.everywhere : Nil
        Hosts.all.each do |host|
          spawn(name: "monitoring-smart-#{host.id}") do
            new(host).call
          rescue error
            Log.warn(exception: error) { "couldn't refresh smart data on host #{host.id}" }
          end
        end
      end

      def call : Nil
        return unless @host.online?
        cache = Monitoring.store.smart(@host.id)
        return if cache && cache.next_at > @now
        fetched = Monitoring.with_timeout(SMART_TIMEOUT, "smart:#{@host.id}") { @host.smart }
        if fetched
          Monitoring.store.store_smart(@host.id, Store::SmartCache.new(fetched, @now + SMART_REFRESH, @now))
        else
          Monitoring.store.store_smart(@host.id, Store::SmartCache.new(cache.try(&.reports), @now + SMART_RETRY, cache.try(&.checked_at)))
        end
      end
    end
  end
end
