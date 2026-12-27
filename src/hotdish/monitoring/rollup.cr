require "./monitoring"

module Hotdish
  module Monitoring
    class Rollup
      MINUTE_RETENTION = 7 * 86400
      HOUR_RETENTION   = 90 * 86400
      PRUNE_HOUR       = 3

      @last_minute : Int64? = nil
      @pruned_day : Int64? = nil
      @hour_cursor : Int64? = nil

      def reset! : Nil
        @last_minute = nil
        @pruned_day = nil
        @hour_cursor = nil
      end

      def run_loops : Nil
        Runtime.every(10.seconds, "monitoring-rollup") { tick(Monitoring.now) }
      end

      def tick(now : Time) : Nil
        unix = now.to_unix
        current = unix // 60 * 60
        last = @last_minute || current - 60
        minute = last + 60
        flushed = 0
        while minute < current && flushed < 60
          write_minute(Monitoring.store, minute)
          minute += 60
          flushed += 1
        end
        Monitoring.store.prune_stale(unix) if flushed > 0
        @last_minute = minute - 60
        hourly(unix)
        day = unix // 86400
        if now.hour == PRUNE_HOUR && @pruned_day != day
          @pruned_day = day
          prune(unix)
          Custom.prune(unix)
          Monitoring.store.prune_stale(unix)
        end
      end

      def write_minute(store : Store, minute_start : Int64) : Int32
        rows = [] of {Store::Key, Float64, Float64}
        store.keys.each do |key|
          points = store.window(key.host_id, key.subject, key.metric, minute_start, minute_start + 59)
          next if points.empty?
          values = points.map(&.[1])
          rows << {key, values.sum / values.size, values.max}
        end
        return 0 if rows.empty?
        Hotdish.db.transaction do |conn|
          rows.each do |(key, avg, max)|
            conn.exec(<<-SQL, key.host_id, key.subject, key.metric, minute_start, avg, max)
              INSERT OR REPLACE INTO metrics_1m (host_id, subject, metric, ts, avg, max) VALUES (?, ?, ?, ?, ?, ?)
              SQL
          end
        end
        rows.size
      end

      def hourly(now : Int64) : Int32
        current_hour = now // 3600 * 3600
        return 0 if @hour_cursor == current_hour
        last_done = Hotdish.db.reader.query_one("SELECT MAX(ts) FROM metrics_1h", as: Int64?)
        start = if last_done
                  last_done + 3600
                else
                  first = Hotdish.db.reader.query_one("SELECT MIN(ts) FROM metrics_1m", as: Int64?)
                  first ? first // 3600 * 3600 : nil
                end
        return 0 unless start
        start = {start, current_hour - 7 * 86400, @hour_cursor || start}.max
        written = 0
        hour = start
        while hour < current_hour
          written += write_hour(hour)
          hour += 3600
        end
        @hour_cursor = current_hour
        Bandwidth.roll(now)
        written
      end

      def write_hour(hour_start : Int64) : Int32
        result = Hotdish.db.writer.exec(<<-SQL, hour_start, hour_start, hour_start + 3600)
          INSERT OR REPLACE INTO metrics_1h (host_id, subject, metric, ts, avg, max)
          SELECT host_id, subject, metric, ?, AVG(avg), MAX(max) FROM metrics_1m
          WHERE ts >= ? AND ts < ?
          GROUP BY host_id, subject, metric
          SQL
        result.rows_affected.to_i32
      end

      def prune(now : Int64) : {Int64, Int64}
        minutes = Hotdish.db.writer.exec("DELETE FROM metrics_1m WHERE ts < ?", now - MINUTE_RETENTION).rows_affected
        hours = Hotdish.db.writer.exec("DELETE FROM metrics_1h WHERE ts < ?", now - HOUR_RETENTION).rows_affected
        Bandwidth.prune(now)
        HostHealth.prune(now)
        {minutes, hours}
      end

      def self.reset! : Nil
        Monitoring.services.rollup.reset!
      end

      def self.run_loops : Nil
        Monitoring.services.rollup.run_loops
      end

      def self.tick(now : Time) : Nil
        Monitoring.services.rollup.tick(now)
      end

      def self.write_minute(store : Store, minute_start : Int64) : Int32
        Monitoring.services.rollup.write_minute(store, minute_start)
      end

      def self.hourly(now : Int64) : Int32
        Monitoring.services.rollup.hourly(now)
      end

      def self.write_hour(hour_start : Int64) : Int32
        Monitoring.services.rollup.write_hour(hour_start)
      end

      def self.prune(now : Int64) : {Int64, Int64}
        Monitoring.services.rollup.prune(now)
      end
    end
  end
end
