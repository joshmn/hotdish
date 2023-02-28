require "json"
require "./backups"
require "./due"

module Hotdish
  module Backups
    record Backup,
      id : Int64,
      host_id : Int64,
      vm_id : Int64?,
      vm_name : String,
      kind : String,
      object_prefix : String,
      status : String,
      size_bytes : Int64?,
      sha256 : String?,
      duration_ms : Int64?,
      manifest : String?,
      error : String?,
      job_id : Int64?,
      started_at : Int64,
      finished_at : Int64? do
      include JSON::Serializable

      COLUMNS = "id, host_id, vm_id, vm_name, kind, object_prefix, status, size_bytes, sha256, duration_ms, manifest, error, job_id, started_at, finished_at"

      def self.from_rs(rs : DB::ResultSet) : Backup
        new(rs.read(Int64), rs.read(Int64), rs.read(Int64?), rs.read(String), rs.read(String), rs.read(String), rs.read(String),
          rs.read(Int64?), rs.read(String?), rs.read(Int64?), rs.read(String?), rs.read(String?), rs.read(Int64?), rs.read(Int64), rs.read(Int64?))
      end

      def succeeded? : Bool
        status == "succeeded"
      end

      def running? : Bool
        status == "running"
      end

      def restorable? : Bool
        succeeded? && kind != "database"
      end

      def started_time : Time
        Time.unix(started_at)
      end
    end

    record Schedule,
      vm_id : Int64,
      frequency : String,
      hour : Int32,
      weekday : Int32,
      keep_daily : Int32,
      keep_weekly : Int32,
      drill_interval_days : Int32 do
      include JSON::Serializable

      COLUMNS     = "vm_id, frequency, hour, weekday, keep_daily, keep_weekly, drill_interval_days"
      FREQUENCIES = ["daily", "weekly", "off"]
      WEEKDAYS    = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]

      def self.from_rs(rs : DB::ResultSet) : Schedule
        new(rs.read(Int64), rs.read(String), rs.read(Int32), rs.read(Int32), rs.read(Int32), rs.read(Int32), rs.read(Int32))
      end

      def off? : Bool
        frequency == "off"
      end

      def weekly? : Bool
        frequency == "weekly"
      end

      def drills_enabled? : Bool
        drill_interval_days > 0
      end

      def summary : String
        case frequency
        when "daily"  then "daily at #{hour.to_s.rjust(2, '0')}:00"
        when "weekly" then "#{WEEKDAYS[weekday]}s at #{hour.to_s.rjust(2, '0')}:00"
        else               "off"
        end
      end
    end

    record Drill,
      id : Int64,
      vm_id : Int64?,
      backup_id : Int64?,
      status : String,
      error : String?,
      duration_ms : Int64?,
      job_id : Int64?,
      started_at : Int64,
      finished_at : Int64? do
      include JSON::Serializable

      COLUMNS = "id, vm_id, backup_id, status, error, duration_ms, job_id, started_at, finished_at"

      def self.from_rs(rs : DB::ResultSet) : Drill
        new(rs.read(Int64), rs.read(Int64?), rs.read(Int64?), rs.read(String), rs.read(String?), rs.read(Int64?), rs.read(Int64?), rs.read(Int64), rs.read(Int64?))
      end
    end

    module Store
      def self.backup(id : Int64) : Backup?
        Hotdish.db.reader.query_one?("SELECT #{Backup::COLUMNS} FROM backups WHERE id = ?", id) { |rs| Backup.from_rs(rs) }
      end

      def self.backups_for(vm_id : Int64, limit : Int32 = 100, include_pruned : Bool = false) : Array(Backup)
        filter = include_pruned ? "" : "AND status != 'pruned'"
        Hotdish.db.reader.query_all("SELECT #{Backup::COLUMNS} FROM backups WHERE vm_id = ? AND kind != 'database' #{filter} ORDER BY started_at DESC, id DESC LIMIT ?", vm_id, limit) { |rs| Backup.from_rs(rs) }
      end

      def self.database_backups(limit : Int32 = 20) : Array(Backup)
        Hotdish.db.reader.query_all("SELECT #{Backup::COLUMNS} FROM backups WHERE kind = 'database' ORDER BY started_at DESC, id DESC LIMIT ?", limit) { |rs| Backup.from_rs(rs) }
      end

      def self.succeeded(vm_id : Int64) : Array(Backup)
        Hotdish.db.reader.query_all("SELECT #{Backup::COLUMNS} FROM backups WHERE vm_id = ? AND status = 'succeeded' AND kind != 'database' ORDER BY started_at DESC, id DESC", vm_id) { |rs| Backup.from_rs(rs) }
      end

      def self.latest_success(vm_id : Int64) : Backup?
        Hotdish.db.reader.query_one?("SELECT #{Backup::COLUMNS} FROM backups WHERE vm_id = ? AND status = 'succeeded' AND kind != 'database' ORDER BY started_at DESC, id DESC LIMIT 1", vm_id) { |rs| Backup.from_rs(rs) }
      end

      def self.latest(vm_id : Int64) : Backup?
        Hotdish.db.reader.query_one?("SELECT #{Backup::COLUMNS} FROM backups WHERE vm_id = ? AND kind != 'database' AND status != 'pruned' ORDER BY started_at DESC, id DESC LIMIT 1", vm_id) { |rs| Backup.from_rs(rs) }
      end

      def self.first_success_at(vm_id : Int64) : Int64?
        Hotdish.db.reader.query_one?("SELECT MIN(started_at) FROM backups WHERE vm_id = ? AND status IN ('succeeded', 'pruned') AND kind != 'database'", vm_id, as: Int64?)
      end

      def self.database_runs_since(since : Int64) : Array(Due::Run)
        Hotdish.db.reader.query_all("SELECT started_at, finished_at, status FROM backups WHERE kind = 'database' AND started_at >= ?", since) do |rs|
          Due::Run.new(rs.read(Int64), rs.read(Int64?), normalize(rs.read(String)))
        end
      end

      def self.running_drills? : Bool
        Hotdish.db.reader.query_one("SELECT COUNT(*) FROM drills WHERE status = 'running'", as: Int64) > 0
      end

      def self.running_backup?(vm_id : Int64) : Bool
        Hotdish.db.reader.query_one("SELECT COUNT(*) FROM backups WHERE vm_id = ? AND status = 'running'", vm_id, as: Int64) > 0
      end

      def self.runs_since(vm_id : Int64, since : Int64) : Array(Due::Run)
        Hotdish.db.reader.query_all("SELECT started_at, finished_at, status FROM backups WHERE vm_id = ? AND kind != 'database' AND started_at >= ?", vm_id, since) do |rs|
          started = rs.read(Int64)
          finished = rs.read(Int64?)
          Due::Run.new(started, finished, normalize(rs.read(String)))
        end
      end

      def self.insert_backup(host_id : Int64, vm_id : Int64?, vm_name : String, kind : String, object_prefix : String) : Int64
        Hotdish.db.writer.exec("INSERT INTO backups (host_id, vm_id, vm_name, kind, object_prefix, status) VALUES (?, ?, ?, ?, ?, 'running')", host_id, vm_id, vm_name, kind, object_prefix).last_insert_id
      end

      def self.attach_job(backup_id : Int64, job_id : Int64) : Nil
        Hotdish.db.writer.exec("UPDATE backups SET job_id = ? WHERE id = ?", job_id, backup_id)
      end

      def self.succeed_backup(id : Int64, result : HostTypes::BackupResult) : Nil
        Hotdish.db.writer.exec("UPDATE backups SET status = 'succeeded', size_bytes = ?, sha256 = ?, duration_ms = ?, manifest = ?, error = NULL, finished_at = CAST(strftime('%s', 'now') AS INTEGER) WHERE id = ?", result.size_bytes, result.sha256, result.duration_ms, result.manifest, id)
      end

      def self.fail_backup(id : Int64, status : String, error : String?) : Nil
        Hotdish.db.writer.exec("UPDATE backups SET status = ?, error = ?, finished_at = CAST(strftime('%s', 'now') AS INTEGER), duration_ms = (CAST(strftime('%s', 'now') AS INTEGER) - started_at) * 1000 WHERE id = ?", status, error, id)
      end

      def self.mark_pruned(id : Int64) : Nil
        Hotdish.db.writer.exec("UPDATE backups SET status = 'pruned' WHERE id = ?", id)
      end

      def self.interrupted : Nil
        Hotdish.db.writer.exec("UPDATE backups SET status = 'failed', error = 'interrupted by a panel restart', finished_at = CAST(strftime('%s', 'now') AS INTEGER) WHERE status = 'running'")
        Hotdish.db.writer.exec("UPDATE drills SET status = 'failed', error = 'interrupted by a panel restart', finished_at = CAST(strftime('%s', 'now') AS INTEGER) WHERE status = 'running'")
      end

      def self.schedule(vm_id : Int64) : Schedule
        Hotdish.db.writer.exec("INSERT OR IGNORE INTO backup_schedules (vm_id) VALUES (?)", vm_id)
        Hotdish.db.reader.query_one("SELECT #{Schedule::COLUMNS} FROM backup_schedules WHERE vm_id = ?", vm_id) { |rs| Schedule.from_rs(rs) }
      end

      def self.save_schedule(schedule : Schedule) : Nil
        Hotdish.db.writer.exec(<<-SQL, schedule.vm_id, schedule.frequency, schedule.hour, schedule.weekday, schedule.keep_daily, schedule.keep_weekly, schedule.drill_interval_days)
          INSERT INTO backup_schedules (vm_id, frequency, hour, weekday, keep_daily, keep_weekly, drill_interval_days) VALUES (?, ?, ?, ?, ?, ?, ?)
          ON CONFLICT (vm_id) DO UPDATE SET frequency = excluded.frequency, hour = excluded.hour, weekday = excluded.weekday,
            keep_daily = excluded.keep_daily, keep_weekly = excluded.keep_weekly, drill_interval_days = excluded.drill_interval_days, updated_at = CAST(strftime('%s', 'now') AS INTEGER)
          SQL
      end

      def self.insert_drill(vm_id : Int64, backup_id : Int64?, status : String = "running", error : String? = nil) : Int64
        finished = status == "running" ? nil : Time.utc.to_unix
        Hotdish.db.writer.exec("INSERT INTO drills (vm_id, backup_id, status, error, finished_at) VALUES (?, ?, ?, ?, ?)", vm_id, backup_id, status, error, finished).last_insert_id
      end

      def self.attach_drill_job(id : Int64, job_id : Int64) : Nil
        Hotdish.db.writer.exec("UPDATE drills SET job_id = ? WHERE id = ?", job_id, id)
      end

      def self.finish_drill(id : Int64, status : String, error : String?) : Nil
        Hotdish.db.writer.exec("UPDATE drills SET status = ?, error = ?, finished_at = CAST(strftime('%s', 'now') AS INTEGER), duration_ms = (CAST(strftime('%s', 'now') AS INTEGER) - started_at) * 1000 WHERE id = ?", status, error, id)
      end

      def self.drills(vm_id : Int64, limit : Int32 = 20) : Array(Drill)
        Hotdish.db.reader.query_all("SELECT #{Drill::COLUMNS} FROM drills WHERE vm_id = ? ORDER BY started_at DESC, id DESC LIMIT ?", vm_id, limit) { |rs| Drill.from_rs(rs) }
      end

      def self.last_drill(vm_id : Int64, statuses : Array(String)? = nil) : Drill?
        if statuses
          marks = statuses.map { "?" }.join(", ")
          args = [vm_id.as(DB::Any)] + statuses.map(&.as(DB::Any))
          Hotdish.db.reader.query_one?("SELECT #{Drill::COLUMNS} FROM drills WHERE vm_id = ? AND status IN (#{marks}) ORDER BY started_at DESC, id DESC LIMIT 1", args: args) { |rs| Drill.from_rs(rs) }
        else
          Hotdish.db.reader.query_one?("SELECT #{Drill::COLUMNS} FROM drills WHERE vm_id = ? ORDER BY started_at DESC, id DESC LIMIT 1", vm_id) { |rs| Drill.from_rs(rs) }
        end
      end

      def self.running_drill?(vm_id : Int64) : Bool
        Hotdish.db.reader.query_one("SELECT COUNT(*) FROM drills WHERE vm_id = ? AND status = 'running'", vm_id, as: Int64) > 0
      end

      def self.alert_threshold(key : String, default : Float64) : Float64
        Hotdish.db.reader.query_one?("SELECT threshold FROM alert_rules WHERE key = ?", key, as: Float64?) || default
      end

      private def self.normalize(status : String) : String
        status == "pruned" ? "succeeded" : status
      end
    end
  end
end
