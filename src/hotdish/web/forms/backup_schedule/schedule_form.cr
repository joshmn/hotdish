module Hotdish
  module Web
    module Forms
      module BackupSchedule
        class ScheduleForm
          def full_every_field(form : HTTP::Params) : Int32?
            raw = form["full_every_days"]?
            return BK::Schedules::KEEP_FULL_EVERY if raw.nil?
            text = raw.strip
            return if text.empty?
            text.to_i? || raise BK::ValidationError.new("full backup interval has to be a number of days, or blank to use the default")
          end

          def schedule_from_form(form : HTTP::Params, current : BK::Schedule) : BK::Schedule
            custom = ->(group : String) do
              case form[group]?
              when "defaults" then false
              when "custom"   then true
              else                 GROUP_FIELDS[group].any? { |key| form.has_key?(key) } ? true : !current.uses_defaults?(group)
              end
            end
            schedule = current.copy_with(
              frequency: form["frequency"]? || current.frequency,
              hour: int(form, "hour", current.hour),
              weekday: int(form, "weekday", current.weekday),
              keep_daily: int(form, "keep_daily", current.keep_daily),
              keep_weekly: int(form, "keep_weekly", current.keep_weekly),
              keep_monthly: int(form, "keep_monthly", current.keep_monthly),
              max_age_days: form.has_key?("max_age_days") ? blank_int(form["max_age_days"], "max_age_days") : current.max_age_days,
              max_size_gb: form.has_key?("max_size_gb") ? blank_int(form["max_size_gb"], "max_size_gb") : current.max_size_gb,
              drill_interval_days: int(form, "drill_interval_days", current.drill_interval_days),
              custom_timing: custom.call("timing"),
              custom_retention: custom.call("retention"),
              custom_size: custom.call("size_limit"),
            )
            full_every = form["full_every"]? == "defaults" ? nil : full_every_field(form)
            full_every = current.full_every_days if full_every == BK::Schedules::KEEP_FULL_EVERY
            if form["full_every"]? == "custom" && full_every.nil?
              raise BK::ValidationError.new("enter the number of days between full backups, or switch to Use defaults")
            end
            schedule.copy_with(full_every_days: full_every, copy_method: custom.call("copy") ? form["copy_method"]? || current.copy_method || BK::ScheduleDefaults.copy_method : nil)
          end

          def blank_int(raw : String, key : String) : Int32?
            text = raw.strip
            return if text.empty?
            text.to_i? || raise BK::ValidationError.new(FIELD_LABELS[key]? || "#{key} has to be a whole number")
          end

          def int(form : HTTP::Params, key : String, default : Int32) : Int32
            raw = form[key]?
            return default if raw.nil?
            blank_int(raw, key) || default
          end
        end
      end
    end
  end
end
