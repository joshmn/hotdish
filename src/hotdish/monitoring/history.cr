require "./monitoring"

module Hotdish
  module Monitoring
    MAX_POINTS = 600

    def self.history(host_id : Int64, subject : String, metric : String, range : Time::Span, now : Time = Monitoring.now, max_points : Int32 = MAX_POINTS) : Array({Int64, Float64})
      to = now.to_unix
      from = to - range.total_seconds.to_i64
      raw = if range <= 5.minutes
              store.window(host_id, subject, metric, from, to)
            elsif range <= 1.hour
              recent_points(host_id, subject, metric, from, to)
            elsif range <= 7.days
              stored_points("metrics_1m", host_id, subject, metric, from, to)
            else
              stored_points("metrics_1h", host_id, subject, metric, from, to)
            end
      downsample(raw, from, to, max_points)
    end

    def self.step(range : Time::Span, max_points : Int32 = MAX_POINTS) : Int64
      seconds = range.total_seconds.to_i64
      base = if range <= 5.minutes
               10_i64
             elsif range <= 7.days
               60_i64
             else
               3600_i64
             end
      {base, (seconds / max_points.to_f).ceil.to_i64}.max
    end

    def self.recent_points(host_id : Int64, subject : String, metric : String, from : Int64, to : Int64) : Array({Int64, Float64})
      live = store.window(host_id, subject, metric, from, to)
      first_live = live.first?.try(&.[0]) || to + 1
      return live if first_live <= from + 4
      older = stored_points("metrics_1m", host_id, subject, metric, from, first_live - 1)
      older + live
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

    def self.downsample(points : Array({Int64, Float64}), from : Int64, to : Int64, max_points : Int32 = MAX_POINTS) : Array({Int64, Float64})
      return points if points.size <= max_points
      width = ((to - from) / max_points.to_f).ceil.to_i64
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
