require "db"

module Hotdish
  module Monitoring
    module Bandwidth
      DAY        = 86_400_i64
      RETENTION  = 731 * DAY
      LIVE_DAYS  = 2
      VM_FILTER  = "subject >= 'vm:' AND subject < 'vm;'"
      MAX_MONTHS = 24

      record Totals, rx : Float64, tx : Float64 do
        def self.zero : Totals
          new(0.0, 0.0)
        end

        def +(other : Totals) : Totals
          Totals.new(rx + other.rx, tx + other.tx)
        end
      end

      record Day, day : Int64, rx : Float64, tx : Float64
      record Usage, subject : String, rx : Float64, tx : Float64

      def self.day_start(unix : Int64) : Int64
        unix // DAY * DAY
      end

      def self.month_start(time : Time) : Time
        Time.utc(time.year, time.month, 1)
      end

      def self.roll(now : Int64) : Nil
        backfill(now) if empty?
        today = day_start(now)
        refresh(today - (LIVE_DAYS - 1) * DAY, today + DAY)
      end

      def self.empty? : Bool
        Hotdish.db.reader.query_one?("SELECT 1 FROM bandwidth_daily LIMIT 1", as: Int64).nil?
      end

      def self.refresh(from : Int64, to : Int64) : Int64
        Hotdish.db.writer.exec(<<-SQL, from, to).rows_affected
          INSERT OR REPLACE INTO bandwidth_daily (host_id, subject, day, rx_bytes, tx_bytes)
          SELECT host_id, subject, ts / 86400 * 86400,
                 SUM(CASE WHEN metric = 'net_rx' THEN avg * 60 ELSE 0.0 END),
                 SUM(CASE WHEN metric = 'net_tx' THEN avg * 60 ELSE 0.0 END)
          FROM metrics_1m
          WHERE metric IN ('net_rx', 'net_tx') AND ts >= ? AND ts < ?
          GROUP BY host_id, subject, ts / 86400
          SQL
      end

      def self.backfill(now : Int64) : Nil
        first_minute = Hotdish.db.reader.query_one("SELECT MIN(ts) FROM metrics_1m", as: Int64?)
        cutoff = first_minute ? day_start(first_minute) + DAY : day_start(now) + DAY
        Hotdish.db.writer.exec(<<-SQL, cutoff)
          INSERT OR REPLACE INTO bandwidth_daily (host_id, subject, day, rx_bytes, tx_bytes)
          SELECT host_id, subject, ts / 86400 * 86400,
                 SUM(CASE WHEN metric = 'net_rx' THEN avg * 3600 ELSE 0.0 END),
                 SUM(CASE WHEN metric = 'net_tx' THEN avg * 3600 ELSE 0.0 END)
          FROM metrics_1h
          WHERE metric IN ('net_rx', 'net_tx') AND ts < ?
          GROUP BY host_id, subject, ts / 86400
          SQL
        refresh(cutoff, day_start(now) + DAY) if first_minute
      end

      def self.prune(now : Int64) : Int64
        Hotdish.db.writer.exec("DELETE FROM bandwidth_daily WHERE day < ?", now - RETENTION).rows_affected
      end

      def self.days(host_id : Int64, subject : String?, from : Int64, to : Int64, now : Int64 = Monitoring.now_unix) : Array(Day)
        totals = Hash(Int64, Totals).new { Totals.zero }
        collect(host_id, subject, from, to, now) { |_, day, usage| totals[day] = totals[day] + usage }
        totals.keys.sort.map { |day| Day.new(day, totals[day].rx, totals[day].tx) }
      end

      def self.total(host_id : Int64, subject : String?, from : Int64, to : Int64, now : Int64 = Monitoring.now_unix) : Totals
        sum = Totals.zero
        collect(host_id, subject, from, to, now) { |_, _, usage| sum += usage }
        sum
      end

      def self.by_subject(host_id : Int64, from : Int64, to : Int64, now : Int64 = Monitoring.now_unix) : Array(Usage)
        totals = Hash(String, Totals).new { Totals.zero }
        collect(host_id, nil, from, to, now) { |subject, _, usage| totals[subject] = totals[subject] + usage }
        totals.map { |subject, usage| Usage.new(subject, usage.rx, usage.tx) }.sort_by! { |usage| -(usage.rx + usage.tx) }
      end

      def self.first_day(host_id : Int64, subject : String?) : Int64?
        filter, args = filter_for(host_id, subject)
        stored = Hotdish.db.reader.query_one("SELECT MIN(day) FROM bandwidth_daily WHERE #{filter}", args: args, as: Int64?)
        live = Hotdish.db.reader.query_one("SELECT MIN(ts) FROM metrics_1m WHERE #{filter} AND metric IN ('net_rx', 'net_tx')", args: args, as: Int64?)
        [stored, live.try { |ts| day_start(ts) }].compact.min?
      end

      def self.months(host_id : Int64, subject : String?, now : Time = Monitoring.now) : Array(Time)
        current = month_start(now)
        first = first_day(host_id, subject).try { |day| month_start(Time.unix(day)) } || current
        list = [] of Time
        month = current
        while month >= first && list.size < MAX_MONTHS
          list << month
          month = month.shift(months: -1)
        end
        list
      end

      private def self.collect(host_id : Int64, subject : String?, from : Int64, to : Int64, now : Int64, & : String, Int64, Totals ->) : Nil
        live_from = day_start(now) - (LIVE_DAYS - 1) * DAY
        filter, args = filter_for(host_id, subject)
        if from < live_from
          stored_args = args + [from.as(DB::Any), {to, live_from}.min.as(DB::Any)]
          Hotdish.db.reader.query_each(<<-SQL, args: stored_args) do |rs|
            SELECT subject, day, rx_bytes, tx_bytes FROM bandwidth_daily
            WHERE #{filter} AND day >= ? AND day < ?
            SQL
            yield rs.read(String), rs.read(Int64), Totals.new(rs.read(Float64), rs.read(Float64))
          end
        end
        if to > live_from
          live_args = args + [{from, live_from}.max.as(DB::Any), to.as(DB::Any)]
          Hotdish.db.reader.query_each(<<-SQL, args: live_args) do |rs|
            SELECT subject, ts / 86400 * 86400,
                   SUM(CASE WHEN metric = 'net_rx' THEN avg * 60 ELSE 0.0 END),
                   SUM(CASE WHEN metric = 'net_tx' THEN avg * 60 ELSE 0.0 END)
            FROM metrics_1m
            WHERE #{filter} AND metric IN ('net_rx', 'net_tx') AND ts >= ? AND ts < ?
            GROUP BY subject, ts / 86400
            SQL
            yield rs.read(String), rs.read(Int64), Totals.new(rs.read(Float64), rs.read(Float64))
          end
        end
      end

      private def self.filter_for(host_id : Int64, subject : String?) : {String, Array(DB::Any)}
        if subject
          {"host_id = ? AND subject = ?", [host_id.as(DB::Any), subject.as(DB::Any)]}
        else
          {"host_id = ? AND #{VM_FILTER}", [host_id.as(DB::Any)]}
        end
      end
    end
  end
end
