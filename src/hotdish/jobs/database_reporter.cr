module Hotdish
  module Jobs
    class DatabaseReporter < Reporter
      SKEW = 60_i64

      getter job_id : Int64
      property? cancelled : Bool = false
      @day_of : Int64? = nil

      def initialize(@job_id : Int64)
      end

      def topic : String
        "job:#{job_id}"
      end

      def log(line : String) : Nil
        relay(Line.new(line))
      end

      def relay(line : Line) : Nil
        placed = place(line)
        return unless Lines.insert(Hotdish.db.writer, job_id, placed)
        Events.publish(topic, "log", {line: Lines.format(placed, day_of), at_ms: placed.at_ms, source: placed.source})
      end

      def store(line : Line) : Bool
        Lines.insert(Hotdish.db.writer, job_id, place(line))
      end

      private def place(line : Line) : Line
        return line unless line.host_id
        earliest = (day_of - SKEW) * 1000
        latest = Line.now_ms + SKEW * 1000
        line.at_ms.in?(earliest..latest) ? line : line.copy_with(at_ms: line.at_ms.clamp(earliest, latest))
      end

      private def day_of : Int64
        @day_of ||= Hotdish.db.reader.query_one?("SELECT created_at FROM jobs WHERE id = ?", job_id, as: Int64) || Time.utc.to_unix
      end

      def progress(progress : Progress) : Nil
        Hotdish.db.writer.exec(<<-SQL, progress.phase, progress.percent, progress.bytes_done, progress.bytes_total, progress.rate, progress.eta_seconds, job_id)
          UPDATE jobs SET phase = ?, percent = ?, bytes_done = ?, bytes_total = COALESCE(?, bytes_total), rate = ?, eta_seconds = ? WHERE id = ?
          SQL
        Hotdish.db.writer.exec(<<-SQL, job_id, progress.phase, job_id, progress.phase)
          INSERT INTO job_phases (job_id, phase, at)
          SELECT ?, ?, unixepoch()
          WHERE COALESCE((SELECT phase FROM job_phases WHERE job_id = ? ORDER BY rowid DESC LIMIT 1), '') != ?
          SQL
        Events.publish(topic, "progress", progress)
      end
    end
  end
end
