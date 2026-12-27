module Hotdish
  module Monitoring
    module Custom
      AGGREGATES = {"average" => "avg(y)", "min" => "min(y)", "max" => "max(y)", "sum" => "sum(y)", "last" => "y, max(ts)"}

      def pinned?(source : String) : Bool
        sql = source == FLEET ? "json_extract(config, '$.dash')=1" : "source=? AND json_extract(config, '$.home')=1"
        args = source == FLEET ? [] of String : [source]
        Hotdish.db.reader.query_one?("SELECT 1 FROM metric_charts WHERE #{sql} LIMIT 1", args: args, as: Int32) == 1
      end

      def data(source : String, dashboard : Bool = false) : String
        db = Hotdish.db.reader
        machines = db.query_all("SELECT 'vm/' || id, name FROM vms UNION ALL SELECT 'host/' || id, name FROM hosts ORDER BY 2", as: {String, String}).to_h
        remote = db.query_one?("SELECT 1 FROM hosts h LEFT JOIN vms v ON v.host_id=h.id WHERE h.kind='remote' AND ('host/' || h.id = ? OR 'vm/' || v.id = ?) LIMIT 1", source, source, as: Int32) == 1
        streams = db.query_all(<<-SQL, source, FLEET, source) do |row|
          SELECT id,source,name,label,kind,unit,precision,interval,blocked,
            (SELECT ts FROM metric_samples WHERE stream_id=s.id ORDER BY ts DESC LIMIT 1),
            (SELECT value FROM metric_samples WHERE stream_id=s.id ORDER BY ts DESC LIMIT 1)
          FROM metric_streams s WHERE ? = ? OR source = ? ORDER BY id
          SQL
          {id: row.read(Int64), source: row.read(String), name: row.read(String), label: row.read(String), kind: row.read(String), unit: row.read(String), precision: row.read(Int32), interval: row.read(Int32), blocked: row.read(Int32) == 1, ts: row.read(Int64?), value: row.read(Float64?)}
        end
        charts = db.query_all("SELECT id, source, config FROM metric_charts WHERE source=? OR ?=1 ORDER BY id", source, dashboard ? 1 : 0) do |row|
          {id: row.read(Int64), source: row.read(String), config: Chart.from_json(row.read(String))}
        end
        charts.select!(&.[:config].dash?) if dashboard
        keys = db.query_all("SELECT id,name,created_at,last_used_at,revoked_at FROM metric_keys WHERE source=? ORDER BY id DESC", source) do |row|
          {id: row.read(Int64), name: row.read(String), created: row.read(Int64), used: row.read(Int64?), revoked: row.read(Int64?)}
        end
        reports = db.query_all("SELECT ts, name, via, status, message FROM metric_reports JOIN metric_keys k ON key_id=k.id WHERE k.source=? ORDER BY metric_reports.id DESC LIMIT 80", source) do |row|
          {ts: row.read(Int64), key: row.read(String), via: row.read(String), status: row.read(Int32), message: row.read(String)}
        end
        alerts = db.query_all("SELECT a.id,stream_id,condition,threshold,duration,enabled FROM metric_alerts a JOIN metric_streams s ON s.id=a.stream_id WHERE source=?", source) do |row|
          {id: row.read(Int64), stream: row.read(Int64), condition: row.read(String), threshold: row.read(Float64), duration: row.read(Int32), enabled: row.read(Int32) == 1}
        end
        limits = db.query_one?("SELECT series_limit, rpm, kib, days FROM metric_sources WHERE source=?", source) do |row|
          {count: row.read(Int32), rpm: row.read(Int32), kib: row.read(Int32), days: row.read(Int32)}
        end
        {remote: remote, machines: machines, streams: streams, charts: charts, keys: keys, reports: reports, alerts: alerts, limits: limits}.to_json
      end

      def series(id : Int64, period : Period, agg : String = "auto", now : Int64 = Monitoring.now_unix) : Series?
        stream = Hotdish.db.reader.query_one?("SELECT kind, interval, days FROM metric_streams JOIN metric_sources USING(source) WHERE id=? AND blocked=0", id, as: {String, Int64, Int64})
        return unless stream
        kind, interval, days = stream
        if agg == "auto"
          agg = kind == "increment" ? "sum" : kind.in?("timestamp", "boolean") ? "last" : "average"
        end
        aggregate = AGGREGATES[agg]? || raise ValidationError.new("Unknown aggregation.")
        width = Monitoring.bucket_width(period.span, 1_i64)
        start = {period.from, now - days * 86400}.max
        value = case kind
                when "counter"   then "(CASE WHEN value < prev THEN value ELSE value - prev END) / (ts - previous_ts)"
                when "timestamp" then "ts - value"
                else                  "value"
                end
        raw = "SELECT ts,value FROM metric_samples WHERE stream_id=? AND ts BETWEEN ? AND ?"
        if kind == "counter"
          raw = "SELECT ts,value,lag(ts) OVER (ORDER BY ts) previous_ts,lag(value) OVER (ORDER BY ts) prev FROM (#{raw})"
        end
        points = Hotdish.db.reader.query_all(<<-SQL, id, start, period.to) do |row|
          SELECT max(#{start}, ts / #{width} * #{width}), #{aggregate}
          FROM (SELECT ts, #{value} y FROM (#{raw}))
          WHERE y IS NOT NULL GROUP BY 1 ORDER BY 1
          SQL
          point = {row.read(Int64), row.read(Float64)}
          row.read(Int64) if agg == "last"
          point
        end
        Series.new(points, {width, interval}.max, "custom", period.from, period.to)
      end

      def prune(now : Int64) : Nil
        Hotdish.db.reader.query_all("SELECT id, days FROM metric_streams JOIN metric_sources USING(source)", as: {Int64, Int64}).each do |id, days|
          Hotdish.db.writer.exec("DELETE FROM metric_samples WHERE stream_id=? AND ts<?", id, now - days * 86400)
        end
      end

      def evaluate(now : Int64 = Monitoring.now_unix) : Nil
        findings = Findings.new
        rules = Hotdish.db.reader.query_all(<<-SQL, as: {Int64, Int64, String, Float64, Int64, String, String, Int64})
          SELECT a.id,stream_id,condition,threshold,duration,source,name,interval
          FROM metric_alerts a JOIN metric_streams s ON a.stream_id=s.id
          WHERE enabled=1 AND blocked=0
          SQL
        rules.each do |id, stream, condition, threshold, minutes, source, name, interval|
          since = now - minutes * 60
          subject = "custom:#{id}"
          latest = Hotdish.db.reader.query_one?("SELECT max(ts) FROM metric_samples WHERE stream_id=?", stream, as: Int64?) || 0_i64
          if condition == "missing"
            next if latest > since
            message = "has not reported"
          else
            next if latest < now - interval * 3
            first = Hotdish.db.reader.query_one?("SELECT max(ts) FROM metric_samples WHERE stream_id=? AND ts<=?", stream, since, as: Int64?)
            next unless first && first >= since - interval * 3
            points = series(stream, Period.new("custom", first, now), condition == "above" ? "min" : "max", now).try(&.points)
            next if !points || points.empty?
            next unless points.all? { |_, v| condition == "above" ? v > threshold : v < threshold }
            message = "has been #{condition} #{threshold}"
          end
          findings.add(subject, "#{machine(source)} · #{name} #{message} for #{minutes} min.")
        end
        Monitoring.services.reconciler.reconcile("custom_metric", findings)
      end
    end
  end
end
