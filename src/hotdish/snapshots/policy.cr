require "../settings"
require "../audit"
require "../vms/vm"
require "./errors"
require "./schedule"

module Hotdish
  module Snapshots
    module Policy
      KEEP_MAX    =       5
      AGE_MAX     =    3650
      GB_MAX      = 100_000
      DEFAULT_KEY = "default"

      SETTINGS = {
        "frequency"    => "snapshot.frequency",
        "hour"         => "snapshot.hour",
        "minute"       => "snapshot.minute",
        "weekday"      => "snapshot.weekday",
        "running_only" => "snapshot.running_only",
        "keep"         => "snapshot.keep",
        "max_age_days" => "snapshot.max_age_days",
        "max_gb"       => "snapshot.max_gb",
      }

      LABELS = {
        "frequency"    => "How often",
        "hour"         => "Hour",
        "minute"       => "Minute",
        "weekday"      => "Day",
        "running_only" => "Only while running",
        "keep"         => "Keep the last",
        "max_age_days" => "Delete after (days)",
        "max_gb"       => "Disk space limit (GB)",
      }

      FREQUENCY_LABELS = {"off" => "Off", "hourly" => "Every hour", "daily" => "Every day", "weekly" => "Every week"}

      def self.defaults : Schedule
        frequency = Settings.string(SETTINGS["frequency"])
        Schedule.new(
          Schedule::FREQUENCIES.includes?(frequency) ? frequency : "off",
          Settings.int(SETTINGS["hour"]).clamp(0, 23),
          Settings.int(SETTINGS["minute"]).clamp(0, 59),
          Settings.int(SETTINGS["weekday"]).clamp(0, 6),
          Settings.bool(SETTINGS["running_only"]),
          Settings.int(SETTINGS["keep"]).clamp(1, KEEP_MAX),
          Settings.int(SETTINGS["max_age_days"]).clamp(0, AGE_MAX),
          Settings.int(SETTINGS["max_gb"]).clamp(0, GB_MAX)
        )
      end

      def self.override(vm_id : Int64) : Override
        Hotdish.db.reader.query_one?(
          "SELECT frequency, hour, minute, weekday, running_only, keep, max_age_days, max_gb FROM snapshot_schedules WHERE vm_id = ?", vm_id
        ) do |rs|
          Override.new(
            rs.read(String?), rs.read(Int64?).try(&.to_i32), rs.read(Int64?).try(&.to_i32), rs.read(Int64?).try(&.to_i32),
            rs.read(Int64?).try { |value| value == 1 }, rs.read(Int64?).try(&.to_i32), rs.read(Int64?).try(&.to_i32), rs.read(Int64?).try(&.to_i32)
          )
        end || Override.new
      end

      def self.effective(vm_id : Int64) : Schedule
        override(vm_id).apply(defaults)
      end

      def self.custom?(vm_id : Int64) : Bool
        !override(vm_id).empty?
      end

      def self.problems(schedule : Schedule) : Array(String)
        errors = [] of String
        errors << "#{LABELS["frequency"]}: pick off, hourly, daily or weekly." unless Schedule::FREQUENCIES.includes?(schedule.frequency)
        errors << "#{LABELS["hour"]}: pick 0 to 23." unless (0..23).includes?(schedule.hour)
        errors << "#{LABELS["minute"]}: pick 0 to 59." unless (0..59).includes?(schedule.minute)
        errors << "#{LABELS["weekday"]}: pick a day of the week." unless (0..6).includes?(schedule.weekday)
        errors << "#{LABELS["keep"]}: pick 1 to #{KEEP_MAX}. A VM can have at most #{KEEP_MAX} snapshots." unless (1..KEEP_MAX).includes?(schedule.keep)
        errors << "#{LABELS["max_age_days"]}: pick 0 to #{AGE_MAX}. 0 keeps them until the count limit." unless (0..AGE_MAX).includes?(schedule.max_age_days)
        errors << "#{LABELS["max_gb"]}: pick 0 to #{GB_MAX}. 0 means no limit." unless (0..GB_MAX).includes?(schedule.max_gb)
        age = schedule.max_age
        if errors.empty? && !schedule.off? && age && age < schedule.interval
          errors << "#{LABELS["max_age_days"]}: #{schedule.max_age_days} #{schedule.max_age_days == 1 ? "day is" : "days are"} shorter than the time between snapshots, so each one would be deleted before the next is taken. Use 7 or more for weekly snapshots, or 0."
        end
        errors
      end

      def self.parse(fields : Hash(String, String)) : Override
        Override.new(
          frequency: pick(fields, "frequency") { |text| Schedule::FREQUENCIES.includes?(text) ? text : nil },
          hour: number(fields, "hour"),
          minute: number(fields, "minute"),
          weekday: number(fields, "weekday"),
          running_only: flag(fields, "running_only"),
          keep: number(fields, "keep"),
          max_age_days: number(fields, "max_age_days"),
          max_gb: number(fields, "max_gb")
        )
      end

      def self.from_settings(values : Hash(String, String)) : Schedule
        base = defaults
        parse(SETTINGS.to_h { |field, key| {field, values[key]? || ""} }).apply(base)
      end

      def self.save(vm : VMs::VM, override : Override, actor : Audit::Actor) : Schedule
        effective = override.apply(defaults)
        errors = problems(effective)
        unless errors.empty?
          Audit.record("snapshot.schedule", actor, vm.name, {"error" => errors.join(" ")}, Audit::Result::Failed)
          raise ValidationError.new(errors.join(" "))
        end
        previous = override(vm.id)
        changes = changes(previous, override)
        return effective if changes.empty?
        if override.empty?
          Hotdish.db.writer.exec("DELETE FROM snapshot_schedules WHERE vm_id = ?", vm.id)
        else
          running = override.running_only
          Hotdish.db.writer.exec(<<-SQL, vm.id, override.frequency, override.hour, override.minute, override.weekday, running.nil? ? nil : (running ? 1 : 0), override.keep, override.max_age_days, override.max_gb)
            INSERT INTO snapshot_schedules (vm_id, frequency, hour, minute, weekday, running_only, keep, max_age_days, max_gb, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, unixepoch())
            ON CONFLICT (vm_id) DO UPDATE SET frequency = excluded.frequency, hour = excluded.hour, minute = excluded.minute,
              weekday = excluded.weekday, running_only = excluded.running_only, keep = excluded.keep,
              max_age_days = excluded.max_age_days, max_gb = excluded.max_gb, updated_at = excluded.updated_at
            SQL
        end
        Audit.record("snapshot.schedule", actor, vm.name, changes)
        effective
      end

      def self.reset(vm : VMs::VM, actor : Audit::Actor) : Schedule
        removed = Hotdish.db.writer.exec("DELETE FROM snapshot_schedules WHERE vm_id = ?", vm.id).rows_affected
        Audit.record("snapshot.schedule_reset", actor, vm.name) if removed > 0
        defaults
      end

      def self.changes(before : Override, after : Override) : Hash(String, String)
        old = before.values
        updated = after.values
        Override::FIELDS.each_with_object({} of String => String) do |field, hash|
          next if old[field]? == updated[field]?
          hash[field] = "#{old[field]? || DEFAULT_KEY} to #{updated[field]? || DEFAULT_KEY}"
        end
      end

      private def self.raw(fields : Hash(String, String), key : String) : String?
        text = fields[key]?.try(&.strip)
        return if text.nil? || text.empty? || text.downcase == DEFAULT_KEY
        text
      end

      private def self.pick(fields : Hash(String, String), key : String, & : String -> String?) : String?
        text = raw(fields, key) || return
        yield(text.downcase) || raise ValidationError.new("#{LABELS[key]}: pick off, hourly, daily or weekly.")
      end

      private def self.number(fields : Hash(String, String), key : String) : Int32?
        text = raw(fields, key) || return
        value = text.to_i64? || raise ValidationError.new("#{LABELS[key]}: enter a whole number.")
        raise ValidationError.new("#{LABELS[key]}: that number is too big.") unless (-1_000_000_i64..1_000_000_i64).includes?(value)
        value.to_i32
      end

      private def self.flag(fields : Hash(String, String), key : String) : Bool?
        text = raw(fields, key).try(&.downcase) || return
        return true if text.in?("true", "yes", "on", "1")
        return false if text.in?("false", "no", "off", "0")
        raise ValidationError.new("#{LABELS[key]}: use yes or no.")
      end
    end
  end
end
