require "./monitoring"

module Hotdish
  module Monitoring
    MAX_POINTS      = 600
    LIVE_SECONDS    = RingBuffer::CAPACITY.to_i64 * SAMPLE_SECONDS
    LIVE_ONLY_SPAN  =  300_i64
    SAMPLE_SECONDS  =    2_i64
    LIVE_STEP       =   10_i64
    MINUTE_SECONDS  =   60_i64
    HOUR_SECONDS    = 3600_i64
    MINUTE_MAX_SPAN = 7_i64 * 86400
    BUCKET_WIDTHS   = [2, 4, 6, 10, 20, 30, 60, 120, 180, 300, 600, 900, 1200, 1800, 3600, 7200, 10800, 14400, 21600, 43200, 86400].map(&.to_i64)
    SOURCE_LIVE     = "live"
    SOURCE_MINUTE   = "1m"
    SOURCE_HOUR     = "1h"

    record Series, points : Array({Int64, Float64}), step : Int64, source : String, from : Int64, to : Int64

    def self.history(host_id : Int64, subject : String, metric : String, range : Time::Span, now : Time = Monitoring.now, max_points : Int32 = MAX_POINTS) : Array({Int64, Float64})
      to = now.to_unix
      series(host_id, subject, metric, to - range.total_seconds.to_i64, to, to, max_points).points
    end

    def self.series(host_id : Int64, subject : String, metric : String, period : Period, now : Int64 = Monitoring.now_unix, max_points : Int32 = MAX_POINTS) : Series
      series(host_id, subject, metric, period.from, period.to, now, max_points)
    end

    def self.series(host_id : Int64, subject : String, metric : String, from : Int64, to : Int64, now : Int64 = Monitoring.now_unix, max_points : Int32 = MAX_POINTS) : Series
      source = source_for(from, to, now)
      raw, sample, min_step = case source
                              when SOURCE_LIVE
                                live_points(host_id, subject, metric, from, to)
                              when SOURCE_MINUTE
                                {stored_points("metrics_1m", host_id, subject, metric, from, to), MINUTE_SECONDS, MINUTE_SECONDS}
                              else
                                {stored_points("metrics_1h", host_id, subject, metric, from, to), HOUR_SECONDS, HOUR_SECONDS}
                              end
      width = bucket_width(to - from, sample, max_points)
      if raw.size > max_points && width > sample
        Series.new(downsample(raw, width), {min_step, width}.max, source, from, to)
      else
        Series.new(raw, min_step, source, from, to)
      end
    end

    def self.temperature_metrics(host_id : Int64) : Array(String)
      stored = Hotdish.db.reader.query_all(
        "SELECT DISTINCT metric FROM metrics_1h WHERE host_id = ? AND subject = 'host' AND metric >= ? AND metric < ?",
        host_id, Store::TEMPERATURE_PREFIX, "temp;", as: String
      )
      (store.temperature_metrics(host_id) + stored).select { |metric| Store.temperature_metric?(metric) }.uniq.sort
    end

    def self.source_for(from : Int64, to : Int64, now : Int64) : String
      span = to - from
      if span <= LIVE_SECONDS && from >= now - LIVE_SECONDS
        SOURCE_LIVE
      elsif span <= MINUTE_MAX_SPAN && from >= now - Rollup::MINUTE_RETENTION
        SOURCE_MINUTE
      else
        SOURCE_HOUR
      end
    end

    def self.bucket_width(span : Int64, sample : Int64, max_points : Int32 = MAX_POINTS) : Int64
      BUCKET_WIDTHS.find { |width| width >= sample && span <= width * max_points } || {sample, (span / max_points.to_f).ceil.to_i64}.max
    end

    def self.live_points(host_id : Int64, subject : String, metric : String, from : Int64, to : Int64) : {Array({Int64, Float64}), Int64, Int64}
      live = store.window(host_id, subject, metric, from, to)
      sample = Checkins.sample_seconds.to_i64
      step = {LIVE_STEP, sample}.max
      return {live, sample, step} if to - from <= LIVE_ONLY_SPAN
      first_live = live.first?.try(&.[0]) || to + 1
      return {live, sample, step} if first_live <= from + {4_i64, sample}.max
      older = stored_points("metrics_1m", host_id, subject, metric, from, {first_live - 1, to}.min)
      return {live, sample, step} if older.empty?
      {older + live, sample, {MINUTE_SECONDS, step}.max}
    end

    def self.stored_points(table : String, host_id : Int64, subject : String, metric : String, from : Int64, to : Int64) : Array({Int64, Float64})
      points = [] of {Int64, Float64}
      Hotdish.db.reader.query_each(<<-SQL, host_id, subject, metric, from, to) do |rs|
        SELECT ts, avg FROM #{table}
        WHERE host_id = ? AND subject = ? AND metric = ? AND ts >= ? AND ts <= ?
        ORDER BY ts
        SQL
        points << {rs.read(Int64), rs.read(Float64)}
      end
      points
    end

    def self.downsample(points : Array({Int64, Float64}), width : Int64) : Array({Int64, Float64})
      width = 1_i64 if width < 1
      result = [] of {Int64, Float64}
      current = nil.as(Int64?)
      sum = 0.0
      count = 0
      points.each do |(ts, value)|
        bucket = ts // width
        if current && bucket != current
          result << {current * width, sum / count}
          sum = 0.0
          count = 0
        end
        current = bucket
        sum += value
        count += 1
      end
      result << {current.not_nil! * width, sum / count} if current
      result
    end
  end
end
