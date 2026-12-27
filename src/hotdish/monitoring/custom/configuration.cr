module Hotdish
  module Monitoring
    module Custom
      struct Line
        include JSON::Serializable
        getter id : Int64
        getter label : String = ""
        getter color : String = ""
      end

      struct Chart
        include JSON::Serializable
        getter title : String
        getter lines : Array(Line)
        getter style : String = "line"
        getter unit : String = ""
        getter agg : String = "auto"
        getter gap : String = "break"
        getter min : Float64?
        getter max : Float64?
        getter warning : Float64?
        getter critical : Float64?
        getter? visible : Bool = true
        getter? dash : Bool = false
        getter? home : Bool = false
        getter? wide : Bool = false

        def validate(source : String) : Nil
          raise ValidationError.new("Give the chart a title.") unless title.strip.size.in?(1..100)
          validate_lines(source)
          raise ValidationError.new("Unknown chart style.") unless %w[line area stacked bar value].includes?(style)
          raise ValidationError.new("Unknown aggregation.") unless %w[auto average min max sum last].includes?(agg)
          raise ValidationError.new("Unknown gap treatment.") unless %w[break zero last].includes?(gap)
          raise ValidationError.new("Shorten the unit.") if unit.size > 20
          raise ValidationError.new("The maximum must exceed the minimum.") if (lo = min) && (hi = max) && lo >= hi
          raise ValidationError.new("Check the axis and threshold values.") unless [min, max, warning, critical].compact.all? { |v| v.abs <= 1e15 }
        end

        private def validate_lines(source : String) : Nil
          raise ValidationError.new("Choose one to six different series.") unless @lines.size.in?(1..6) && @lines.uniq(&.id).size == @lines.size
          @lines.each do |line|
            raise ValidationError.new("Check the series label or color.") unless line.label.size <= 100 && (line.color.empty? || line.color.matches?(/\A#[a-f0-9]{6}\z/i))
            owner = Hotdish.db.reader.query_one?("SELECT source FROM metric_streams WHERE id = ? AND blocked = 0", line.id, as: String)
            raise ValidationError.new("Choose available metrics.") unless owner && (source == FLEET || owner == source)
          end
        end
      end

      private def text(input : Fields, field : String, limit : Int32 = 100) : String
        value = input[field]?.try(&.as_s?).try(&.strip)
        raise ValidationError.new("Check #{field}.") unless value && value.size.in?(1..limit)
        value
      end

      private def number(input : Fields, field : String, min : Int32 = 1, max : Int32 = Int32::MAX) : Int64
        value = input[field]?.try(&.as_i64?)
        raise ValidationError.new("Check #{field}.") unless value && value.in?(min..max)
        value
      end

      def change(source : String, action : String, input : Fields, actor : Audit::Actor) : Nil
        id = input["id"]?.try(&.as_i64?)
        raise ValidationError.new("Invalid ID.") if input.has_key?("id") && !id
        raise ValidationError.new("Choose a machine.") if source == FLEET && !action.in?("chart", "delete-chart")
        saved = apply(source, action, id, input)
        raise ValidationError.new("Check the target, confirmation and series limit.") if saved.rows_affected == 0
        Audit.record("metric.#{action}", actor, target: source, details: {id: id || saved.last_insert_id})
      end

      private def apply(source : String, action : String, id : Int64?, input : Fields) : DB::ExecResult
        case action
        when "revoke"
          Hotdish.db.writer.exec("UPDATE metric_keys SET revoked_at = ? WHERE source = ? AND id = ? AND name = ? AND revoked_at IS NULL", Monitoring.now_unix, source, id, text(input, "confirm"))
        when "chart"
          save_chart(source, id, input)
        when "delete-chart"
          Hotdish.db.writer.exec("DELETE FROM metric_charts WHERE source = ? AND id = ? AND json_extract(config,'$.title') = ?", source, id, text(input, "confirm"))
        when "metric"
          kind = text(input, "kind")
          raise ValidationError.new("Unknown metric type.") unless KINDS.includes?(kind)
          Hotdish.db.writer.exec("UPDATE metric_streams SET label=?,kind=?,unit=?,precision=?,interval=? WHERE source=? AND id=?", text(input, "label", 150), kind, text(input, "unit", 20), number(input, "precision", 0, 6), number(input, "interval", 1, 86400), source, id)
        when "block"
          block_metric(source, id, input)
        when "restore"
          Hotdish.db.writer.exec("UPDATE metric_streams SET blocked=0 WHERE source=? AND id=? AND blocked=1 AND (SELECT count(*) FROM metric_streams WHERE source=? AND blocked=0) < (SELECT series_limit FROM metric_sources WHERE source=?)", source, id, source, source)
        when "limits"
          count = number(input, "count", 1, 300)
          Hotdish.db.writer.exec("UPDATE metric_sources SET series_limit=?,rpm=?,kib=?,days=? WHERE source=? AND (SELECT count(*) FROM metric_streams WHERE source=? AND blocked=0)<=?", count, number(input, "rpm", 1, 600), number(input, "kib", 1, 512), number(input, "days", 1, 90), source, source, count)
        when "alert"
          save_alert(source, id, input)
        when "delete-alert"
          Hotdish.db.writer.exec("DELETE FROM metric_alerts WHERE id=? AND stream_id IN (SELECT id FROM metric_streams WHERE source=? AND name=?)", id, source, text(input, "confirm", 200))
        else
          raise ValidationError.new("Unknown action.")
        end
      rescue JSON::ParseException
        raise ValidationError.new("Check the chart settings.")
      end

      private def save_chart(source : String, id : Int64?, input : Fields) : DB::ExecResult
        config = Chart.from_json(input.to_json)
        config.validate(source)
        if id
          Hotdish.db.writer.exec("UPDATE metric_charts SET config = ? WHERE source = ? AND id = ?", config.to_json, source, id)
        else
          Hotdish.db.writer.exec("INSERT INTO metric_charts(source,config) VALUES (?,?)", source, config.to_json)
        end
      end

      private def block_metric(source : String, id : Int64?, input : Fields) : DB::ExecResult
        Hotdish.db.transaction do |conn|
          result = conn.exec("UPDATE metric_streams SET blocked=1 WHERE source=? AND id=? AND name=? AND blocked=0", source, id, text(input, "confirm", 200))
          if result.rows_affected > 0 && input["purge"]?.try(&.as_bool?)
            conn.exec("DELETE FROM metric_samples WHERE stream_id=?", id)
          end
          result
        end
      end

      private def save_alert(source : String, id : Int64?, input : Fields) : DB::ExecResult
        stream = number(input, "stream")
        condition = text(input, "condition")
        value = input["threshold"]?.try(&.as_f?)
        duration = number(input, "duration", 1, 1440)
        enabled = input["enabled"]?.try(&.as_bool?) == true ? 1 : 0
        raise ValidationError.new("Check the alert condition.") unless condition.in?("above", "below", "missing") && value && value.abs <= 1e15
        raise ValidationError.new("Choose a metric on this machine.") unless Hotdish.db.reader.query_one?("SELECT 1 FROM metric_streams WHERE id=? AND source=? AND blocked=0", stream, source, as: Int32)
        if id
          Hotdish.db.writer.exec("UPDATE metric_alerts SET stream_id=?, condition=?, threshold=?, duration=?, enabled=? WHERE id=? AND stream_id IN (SELECT id FROM metric_streams WHERE source=?)", stream, condition, value, duration, enabled, id, source)
        else
          Hotdish.db.writer.exec("INSERT INTO metric_alerts(stream_id,condition,threshold,duration,enabled) VALUES (?,?,?,?,?)", stream, condition, value, duration, enabled)
        end
      end
    end
  end
end
