module Hotdish
  module Backups
    class ScheduleRepository
      def schedule(vm_id : Int64) : Schedule
        stored = Hotdish.db.reader.query_one?("SELECT #{Schedule::COLUMNS} FROM backup_schedules WHERE vm_id = ?", vm_id) { |rs| Schedule.from_rs(rs) }
        stored ? stored.resolved : Schedule.default(vm_id)
      end

      def schedule_changed_at(vm_id : Int64) : Int64?
        Hotdish.db.reader.query_one?("SELECT updated_at FROM backup_schedules WHERE vm_id = ?", vm_id, as: Int64)
      end

      def save_schedule(schedule : Schedule) : Nil
        Hotdish.db.writer.exec(<<-SQL, schedule.vm_id, schedule.frequency, schedule.hour, schedule.weekday, schedule.keep_daily, schedule.keep_weekly, schedule.drill_interval_days, schedule.full_every_days, schedule.keep_monthly, schedule.max_age_days, schedule.max_size_gb, schedule.custom_timing ? 1 : 0, schedule.custom_retention ? 1 : 0, schedule.custom_size ? 1 : 0, schedule.copy_method)
          INSERT INTO backup_schedules (vm_id, frequency, hour, weekday, keep_daily, keep_weekly, drill_interval_days, full_every_days, keep_monthly, max_age_days, max_size_gb, custom_timing, custom_retention, custom_size, copy_method)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
          ON CONFLICT (vm_id) DO UPDATE SET frequency = excluded.frequency, hour = excluded.hour, weekday = excluded.weekday,
            keep_daily = excluded.keep_daily, keep_weekly = excluded.keep_weekly, drill_interval_days = excluded.drill_interval_days,
            full_every_days = excluded.full_every_days, keep_monthly = excluded.keep_monthly, max_age_days = excluded.max_age_days,
            max_size_gb = excluded.max_size_gb, custom_timing = excluded.custom_timing, custom_retention = excluded.custom_retention,
            custom_size = excluded.custom_size, copy_method = excluded.copy_method, updated_at = unixepoch()
          SQL
      end

      def default_timing_changed : Nil
        Hotdish.db.writer.exec("UPDATE backup_schedules SET updated_at = unixepoch() WHERE custom_timing = 0")
      end

      def defaults_changed(keys : Enumerable(String)) : Nil
        default_timing_changed if keys.any? { |key| ScheduleDefaults::TIMING.includes?(key) }
      end

      def vms_using_defaults : Int64
        Hotdish.db.reader.query_one("SELECT COUNT(*) FROM backup_schedules WHERE custom_timing = 0 OR custom_retention = 0 OR custom_size = 0 OR full_every_days IS NULL", as: Int64)
      end
    end
  end
end
