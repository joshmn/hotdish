require "db"

module Hotdish
  module Jobs
    record Line,
      text : String,
      at_ms : Int64 = Time.utc.to_unix_ms,
      host_id : Int64? = nil,
      source : String? = nil,
      ref : String? = nil,
      seq : Int64? = nil do
      def self.now_ms : Int64
        Time.utc.to_unix_ms
      end
    end

    module Lines
      FIELD_LIMIT = 4096
      COLUMNS     = "line, at_ms, host_id, source, ref, seq"

      def self.clip(text : String) : String
        return text if text.size <= FIELD_LIMIT
        "#{text[0, FIELD_LIMIT]} (cut short, the whole line was #{text.size} characters)"
      end

      def self.insert(db : DB::Database | DB::Connection, job_id : Int64, line : Line) : Bool
        db.exec(<<-SQL, job_id, line.at_ms, line.host_id, line.source, line.ref, line.seq, clip(line.text)).rows_affected == 1
          INSERT OR IGNORE INTO job_lines (job_id, at_ms, host_id, source, ref, seq, line) VALUES (?, ?, ?, ?, ?, ?, ?)
          SQL
      end

      def self.for(job_id : Int64) : Array(Line)
        Hotdish.db.reader.query_all("SELECT #{COLUMNS} FROM job_lines WHERE job_id = ? ORDER BY at_ms, COALESCE(seq, 0), id", job_id) do |rs|
          Line.new(rs.read(String), rs.read(Int64), rs.read(Int64?), rs.read(String?), rs.read(String?), rs.read(Int64?))
        end
      end

      def self.seqs(job_id : Int64, ref : String) : Set(Int64)
        Hotdish.db.reader.query_all("SELECT seq FROM job_lines WHERE job_id = ? AND ref = ? AND seq IS NOT NULL", job_id, ref, as: Int64).to_set
      end

      def self.from_host?(job_id : Int64, host_id : Int64) : Bool
        Hotdish.db.reader.query_one?("SELECT 1 FROM job_lines WHERE job_id = ? AND host_id = ? LIMIT 1", job_id, host_id, as: Int32) == 1
      end

      def self.stamp(at_ms : Int64, day_of : Int64, location : Time::Location = Time::Location.local) : String
        at = Time.unix_ms(at_ms).in(location)
        first = Time.unix(day_of).in(location)
        same_day = at.year == first.year && at.day_of_year == first.day_of_year
        at.to_s(same_day ? "%H:%M:%S" : "%b %-d %H:%M:%S")
      end

      def self.format(line : Line, day_of : Int64, location : Time::Location = Time::Location.local) : String
        prefix = line.source.try { |source| "#{source}: " } || ""
        "#{stamp(line.at_ms, day_of, location)} #{prefix}#{clip(line.text)}"
      end

      def self.render(lines : Array(Line), day_of : Int64, location : Time::Location = Time::Location.local) : String
        String.build do |io|
          lines.each { |line| io << format(line, day_of, location) << '\n' }
        end
      end

      def self.text(job_id : Int64, legacy : String, day_of : Int64, location : Time::Location = Time::Location.local) : String
        legacy + render(self.for(job_id), day_of, location)
      end
    end
  end
end
