module Hotdish
  module Web
    module Forms
      module BackupSchedule
        class ScheduleJson
          def schedule_json(schedule : BK::Schedule) : Hash(String, (Int32 | Int64 | String | Hash(String, Bool))?)
            json = {
              "vm_id"               => schedule.vm_id,
              "frequency"           => schedule.frequency,
              "hour"                => schedule.hour,
              "weekday"             => schedule.weekday,
              "keep_daily"          => schedule.keep_daily,
              "keep_weekly"         => schedule.keep_weekly,
              "keep_monthly"        => schedule.keep_monthly,
              "max_age_days"        => schedule.max_age_days,
              "max_size_gb"         => schedule.max_size_gb,
              "full_every"          => schedule.full_every,
              "copy_method"         => schedule.stream? ? "stream" : "host",
              "drill_interval_days" => schedule.drill_interval_days,
              "uses_defaults"       => schedule.uses_defaults,
            } of String => (Int32 | Int64 | String | Hash(String, Bool))?
            schedule.full_every_days.try { |days| json["full_every_days"] = days }
            json
          end
        end
      end
    end
  end
end
