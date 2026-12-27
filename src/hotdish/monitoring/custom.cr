require "digest/sha256"
require "random/secure"
require "./monitoring"

module Hotdish
  module Monitoring
    module Custom
      extend self

      FLEET = "fleet/0"
      KINDS = %w[gauge counter increment duration boolean timestamp]
      alias Fields = Hash(String, JSON::Any)

      record Key, id : Int64, source : String, series_limit : Int32, rpm : Int32, kib : Int32, days : Int32
      record Result, status : Int32, message : String
      record Reading, name : String, kind : String, ts : Int64, value : Float64

      def machine(source : String) : String?
        return "All machines" if source == FLEET
        kind, _, id = source.partition("/")
        table = case kind
                when "vm"   then "vms"
                when "host" then "hosts"
                else             return
                end
        return unless id.matches?(/\A[1-9][0-9]*\z/) && id.to_i64?
        Hotdish.db.reader.query_one?("SELECT name FROM #{table} WHERE id = ?", id.to_i64, as: String)
      end

      def issue(source : String, name : String, actor : Audit::Actor) : String
        raise ValidationError.new("Choose a VM or host.") if source == FLEET || !machine(source)
        name = name.strip
        raise ValidationError.new("Give the key a name up to 60 characters.") unless name.size.in?(1..60)
        secret = "hdm_" + Random::Secure.urlsafe_base64(32, padding: false)
        kind, _, id = source.partition("/")
        key_id = Hotdish.db.transaction do |conn|
          conn.exec("INSERT OR IGNORE INTO metric_sources(source, #{kind}_id) VALUES (?, ?)", source, id.to_i64)
          if conn.query_one?("SELECT 1 FROM metric_keys WHERE source = ? AND lower(name) = lower(?) AND revoked_at IS NULL", source, name, as: Int32)
            raise ValidationError.new("An active key already has that name.")
          end
          conn.exec("INSERT INTO metric_keys(source, name, digest, created_at) VALUES (?, ?, ?, ?)", source, name, Digest::SHA256.hexdigest(secret), Monitoring.now_unix).last_insert_id
        end
        Audit.record("metric.key.create", actor, target: source, details: {id: key_id})
        secret
      end

      def authenticate(secret : String) : Key?
        return unless secret.starts_with?("hdm_") && secret.bytesize == 47
        Hotdish.db.reader.query_one?(<<-SQL, Digest::SHA256.hexdigest(secret)) do |row|
          SELECT k.id, k.source, s.series_limit, s.rpm, s.kib, s.days
          FROM metric_keys k JOIN metric_sources s USING(source)
          WHERE k.digest = ? AND k.revoked_at IS NULL
          SQL
          Key.new(row.read(Int64), row.read(String), row.read(Int32), row.read(Int32), row.read(Int32), row.read(Int32))
        end
      end

      def relay_owner?(key : Key, host_id : Int64, db : DB::Database | DB::Connection = Hotdish.db.reader) : Bool
        db.query_one?("SELECT 1 FROM metric_sources s LEFT JOIN vms v ON v.id=s.vm_id WHERE s.source=? AND coalesce(s.host_id,v.host_id)=?", key.source, host_id, as: Int32) == 1
      end

      def ingest(key : Key, fields : Fields, bytes : Int64, now : Int64 = Monitoring.now_unix, via : String = "HTTPS", relay_host_id : Int64? = nil) : Result
        return reject(key, 413, "Report exceeds the size limit.", now, via) if bytes > key.kib * 1024
        readings = parse(fields, now, key.days)
        Hotdish.db.transaction do |conn|
          unless conn.query_one?("SELECT 1 FROM metric_keys WHERE id = ? AND revoked_at IS NULL", key.id, as: Int32)
            next Result.new(401, "Reporting key revoked.")
          end
          if relay_host_id && !relay_owner?(key, relay_host_id, conn)
            next Result.new(403, "This machine belongs to another host.")
          end
          recent = conn.query_one("SELECT count(*) FROM metric_reports WHERE source = ? AND status = 202 AND ts > ?", key.source, now - 60, as: Int32)
          if recent >= key.rpm
            next log(conn, key, 429, "Reporting limit reached. Try again in a minute.", now, via)
          end
          store(conn, key, readings)
          conn.exec("UPDATE metric_keys SET last_used_at = ? WHERE id = ?", now, key.id)
          log(conn, key, 202, "Accepted #{readings.size} reading#{readings.size == 1 ? "" : "s"}.", now, via)
        end
      rescue error : ValidationError
        reject(key, 422, error.message.to_s, now, via)
      end

      private def store(conn : DB::Connection, key : Key, readings : Array(Reading)) : Nil
        count = conn.query_one("SELECT count(*) FROM metric_streams WHERE source = ? AND blocked = 0", key.source, as: Int32)
        readings.each do |reading|
          stream = conn.query_one?("SELECT id, kind, blocked FROM metric_streams WHERE source = ? AND name = ?", key.source, reading.name, as: {Int64, String, Int32})
          if stream
            raise ValidationError.new("This metric is blocked.") if stream[2] == 1
            raise ValidationError.new("The type does not match the saved metric.") unless reading.kind.empty? || stream[1] == reading.kind
            id, kind = stream
          else
            count += 1
            raise ValidationError.new("Too many series. Reduce dimensions or raise the limit.") if count > key.series_limit
            kind = reading.kind.presence || "gauge"
            id = discover(conn, key.source, reading.name, kind)
          end
          validate_value(kind, reading)
          conn.exec("INSERT OR REPLACE INTO metric_samples(stream_id,ts,value) VALUES (?,?,?)", id, reading.ts, reading.value)
        end
      end

      def reject(key : Key, status : Int32, message : String, now : Int64 = Monitoring.now_unix, via : String = "HTTPS") : Result
        Hotdish.db.transaction { |conn| log(conn, key, status, message, now, via) }
      end

      private def log(conn : DB::Connection, key : Key, status : Int32, message : String, now : Int64, via : String) : Result
        conn.exec("INSERT INTO metric_reports(source,key_id,ts,status,message,via) SELECT source,id,?,?,?,? FROM metric_keys WHERE id = ?", now, status, message, via, key.id)
        conn.exec("DELETE FROM metric_reports WHERE source = ? AND id <= (SELECT id FROM metric_reports WHERE source = ? ORDER BY id DESC LIMIT 1 OFFSET 80) AND (ts <= ? OR status != 202)", key.source, key.source, now - 60)
        Result.new(status, message)
      end

      private def discover(conn : DB::Connection, source : String, name : String, kind : String) : Int64
        base, _, dims = name.partition("{")
        label = base.tr("_", " ").capitalize
        label += " · " + dims.rchop("}").split(',').map(&.partition('=')[2]).join(" / ") unless dims.empty?
        unit = base.ends_with?("_ms") ? "ms" : base.ends_with?("_percent") ? "percent" : kind == "duration" ? "s" : "number"
        id = conn.exec("INSERT INTO metric_streams(source,name,label,kind,unit) VALUES (?,?,?,?,?)", source, name, label, kind, unit).last_insert_id
        config = {title: label[0, 100], lines: [{id: id}], style: kind == "increment" ? "bar" : "line"}
        conn.exec("INSERT INTO metric_charts(source,config) VALUES (?,?)", source, config.to_json)
        id
      end

      private def parse(fields : Fields, now : Int64, days : Int32) : Array(Reading)
        batch = fields["readings"]?.try(&.as_a?)
        entries = if batch
                    raise ValidationError.new("Use only at and readings in a batch.") unless (fields.keys - %w[at readings]).empty?
                    batch.map { |item| item.as_h? || raise ValidationError.new("Each reading must be an object.") }
                  else
                    fields.map { |metric, value| {"metric" => JSON::Any.new(metric), "value" => value} }
                  end
        raise ValidationError.new("Send 1 to 24 readings in a report.") unless entries.size.in?(1..24)
        seen = Set(String).new
        entries.map do |entry|
          reading = parse_reading(entry, batch ? fields["at"]? : nil, now, days)
          raise ValidationError.new("Each series can appear once per report.") unless seen.add?(reading.name)
          reading
        end
      end

      private def parse_reading(entry : Fields, default_time : JSON::Any?, now : Int64, days : Int32) : Reading
        raise ValidationError.new("Unknown reading field.") unless (entry.keys - %w[metric value type dimensions at]).empty?
        metric = entry["metric"]?.try(&.as_s?)
        raise ValidationError.new("Use a metric name like queue_depth, up to 48 characters.") unless metric && metric.matches?(/\A[a-z][a-z0-9_]{0,47}\z/)
        value = entry["value"]?.try(&.as_f?)
        raise ValidationError.new("Expected a numeric reading between -10¹⁵ and 10¹⁵.") unless value && value.abs <= 1e15
        kind = entry["type"]?.try(&.as_s?) || ""
        raise ValidationError.new("Unknown metric type.") if entry.has_key?("type") && !KINDS.includes?(kind)
        ts = sample_time(entry["at"]? || default_time, now, days)
        Reading.new(metric + dimensions(entry["dimensions"]?), kind, ts, value)
      end

      private def sample_time(stamp : JSON::Any?, now : Int64, days : Int32) : Int64
        return now unless stamp
        ts = stamp.as_i64?
        raise ValidationError.new("Use Unix seconds within retention and up to now.") unless ts && ts.in?((now - days * 86400)..now)
        ts
      end

      private def dimensions(input : JSON::Any?) : String
        return "" unless input
        values = input.as_h?
        raise ValidationError.new("Use up to three dimensions.") unless values && values.size <= 3
        return "" if values.empty?
        pairs = values.keys.sort!.map do |key|
          value = values[key].as_s?
          unless key.matches?(/\A[a-z][a-z0-9_]{0,15}\z/) && value && value.matches?(/\A[a-zA-Z0-9_.-]{1,24}\z/)
            raise ValidationError.new("Use short names and simple text values for dimensions.")
          end
          "#{key}=#{value}"
        end
        "{#{pairs.join(',')}}"
      end

      private def validate_value(kind : String, reading : Reading) : Nil
        value = reading.value
        case kind
        when "boolean"
          raise ValidationError.new("Booleans accept 0 or 1.") unless value.in?(0.0, 1.0)
        when "counter", "duration"
          raise ValidationError.new("Counters and durations must be nonnegative.") if value < 0
        when "timestamp"
          raise ValidationError.new("Event time must be at or before report time.") unless value.in?(0.0..reading.ts.to_f)
        end
      end
    end
  end
end
