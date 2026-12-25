require "./host_health/assessment"

module Hotdish
  module Monitoring
    module HostHealth
      INTERVALS = {0 => "Off", 3600 => "Hourly", 21600 => "Every 6 hours", 86400 => "Daily"}
      PAGE_SIZE = 20

      record Schedule, interval_seconds : Int32, next_at : Int64?
      record Entry, id : Int64, actor : String?, report : Report
      alias Point = Tuple(Int64, Float64?, Float64?)

      def self.start : Nil
        first = true
        Runtime.every(1.minute, "host-health") do
          tick unless first
          first = false
        end
      end

      def self.current(host_id : Int64, now : Int64 = Monitoring.now_unix) : Report
        Assessment.new(host_id, now).call
      end

      def self.check(host_id : Int64, actor : Audit::Actor, now : Int64 = Monitoring.now_unix) : Report
        report = current(host_id, now)
        id = Hotdish.db.transaction { |conn| save(conn, host_id, report, actor.name) }
        Audit.record("host.health_check", actor, "host:#{host_id}", {check_id: id, status: report.status})
        report
      end

      def self.schedule(host_id : Int64) : Schedule
        Hotdish.db.reader.query_one?("SELECT interval_seconds, next_at FROM host_health_schedules WHERE host_id = ?", host_id) do |rs|
          Schedule.new(rs.read(Int32), rs.read(Int64))
        end || Schedule.new(0, nil)
      end

      def self.configure(host_id : Int64, interval : Int32, actor : Audit::Actor, now : Int64 = Monitoring.now_unix) : Nil
        raise ValidationError.new("Choose a routine check interval.") unless INTERVALS.has_key?(interval)
        if interval.zero?
          Hotdish.db.writer.exec("DELETE FROM host_health_schedules WHERE host_id = ?", host_id)
        else
          Hotdish.db.writer.exec(<<-SQL, host_id, interval, now + interval)
            INSERT INTO host_health_schedules (host_id, interval_seconds, next_at) VALUES (?, ?, ?)
            ON CONFLICT(host_id) DO UPDATE SET interval_seconds = excluded.interval_seconds, next_at = excluded.next_at
            WHERE interval_seconds != excluded.interval_seconds
            SQL
        end
        Audit.record("host.health_schedule", actor, "host:#{host_id}", {interval_seconds: interval})
      end

      def self.tick(now : Int64 = Monitoring.now_unix) : Nil
        due = Hotdish.db.reader.query_all("SELECT host_id, next_at FROM host_health_schedules WHERE next_at <= ?", now, as: {Int64, Int64})
        due.each do |(id, scheduled)|
          break if Runtime.stopping?
          report = current(id, now)
          Hotdish.db.transaction do |conn|
            result = conn.exec(<<-SQL, now, id, scheduled)
              UPDATE host_health_schedules SET next_at = next_at + ((? - next_at) / interval_seconds + 1) * interval_seconds
              WHERE host_id = ? AND next_at = ?
              SQL
            save(conn, id, report, nil) if result.rows_affected == 1
          end
        rescue error
          Log.warn(exception: error) { "couldn't record a routine health check for host #{id}" }
        end
      end

      def self.last_id(host_id : Int64) : Int64?
        Hotdish.db.reader.query_one?("SELECT id FROM host_health_checks WHERE host_id = ? ORDER BY checked_at DESC, id DESC LIMIT 1", host_id, as: Int64)
      end

      def self.history(host_id : Int64, since : Int64, page : Int32, issues : Bool) : Array(Entry)
        filter = issues ? "AND status != 'passed'" : ""
        Hotdish.db.reader.query_all(<<-SQL, host_id, since, PAGE_SIZE + 1, (page.to_i64 - 1) * PAGE_SIZE) do |rs|
          SELECT id, actor, report FROM host_health_checks
          WHERE host_id = ? AND checked_at >= ? #{filter}
          ORDER BY checked_at DESC, id DESC LIMIT ? OFFSET ?
          SQL
          Entry.new(rs.read(Int64), rs.read(String?), Report.from_json(rs.read(String)))
        end
      end

      def self.trend(host_id : Int64, since : Int64) : Array(Point)
        Hotdish.db.reader.query_all(<<-SQL, host_id, since) do |rs|
          SELECT checked_at, MAX(ram_percent), MAX(disk_percent) FROM host_health_checks
          WHERE host_id = ? AND checked_at >= ? GROUP BY checked_at ORDER BY checked_at
          SQL
          {rs.read(Int64), rs.read(Float64?), rs.read(Float64?)}
        end
      end

      def self.prune(now : Int64) : Nil
        Hotdish.db.writer.exec("DELETE FROM host_health_checks WHERE checked_at < ?", now - Period::RETENTION)
      end

      private def self.save(conn : DB::Connection, id : Int64, report : Report, actor : String?) : Int64
        conn.exec(<<-SQL, id, report.checked_at, actor, report.status, report.ram_percent, report.disk_percent, report.to_json).last_insert_id
          INSERT INTO host_health_checks (host_id, checked_at, actor, status, ram_percent, disk_percent, report)
          VALUES (?, ?, ?, ?, ?, ?, ?)
          SQL
      end
    end
  end
end
