module Hotdish
  module Monitoring
    class QuietHosts
      DEFAULT_OFFLINE = Checkins::OFFLINE_DEFAULT.to_f

      def initialize(@now : Int64, @limit : Int64 = QuietHosts.offline_limit)
      end

      def self.offline_limit(rule : Rule? = Rules.find("host_offline")) : Int64
        (rule.try(&.threshold) || DEFAULT_OFFLINE).to_i64
      end

      def call : Array({Int64, String, Int64})
        rows = Hotdish.db.reader.query_all("SELECT id, name, last_seen_at FROM hosts WHERE kind = 'remote' AND last_seen_at IS NOT NULL ORDER BY id") { |rs| {rs.read(Int64), rs.read(String), rs.read(Int64)} }
        rows.compact_map do |(id, name, last_seen)|
          silent = @now - last_seen
          {id, name, silent} if silent > @limit
        end
      end
    end
  end
end
