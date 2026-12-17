module Hotdish
  module Web
    module Forms
      module BackupSchedule
        class ScheduleJsonInput
          def schedule_from_json(body : Hash, current : BK::Schedule) : BK::Schedule
            defaults = {} of String => Bool
            case marks = body["uses_defaults"]?
            when Bool
              GROUP_FIELDS.each_key { |group| defaults[group] = marks }
            when Hash
              marks.each do |group, value|
                raise BK::ValidationError.new("uses_defaults accepts only #{GROUP_FIELDS.keys.join(", ")}") unless GROUP_FIELDS.has_key?(group)
                raw = value.is_a?(JSON::Any) ? value.raw : value
                raise BK::ValidationError.new("uses_defaults.#{group} has to be true or false") unless raw.is_a?(Bool)
                defaults[group] = raw
              end
            when Nil
            else
              raise BK::ValidationError.new("uses_defaults has to be true, false, or an object like {\"retention\": true}")
            end
            GROUP_FIELDS.each do |group, keys|
              sent = keys.select { |key| body.has_key?(key) }
              if defaults[group]? == true && !sent.empty?
                raise BK::ValidationError.new("#{group} is set to use the defaults, so #{sent.join(", ")} can't be set with it")
              end
            end
            custom = ->(group : String) do
              mark = defaults[group]?
              if mark.nil?
                GROUP_FIELDS[group].any? { |key| body.has_key?(key) } ? true : !current.uses_defaults?(group)
              else
                !mark
              end
            end
            frequency = body.has_key?("frequency") ? (body["frequency"].as?(String) || raise BK::ValidationError.new("frequency must be daily, weekly or off")) : current.frequency
            schedule = current.copy_with(
              frequency: frequency,
              hour: json_int(body, "hour") || current.hour,
              weekday: json_int(body, "weekday") || current.weekday,
              keep_daily: json_int(body, "keep_daily") || current.keep_daily,
              keep_weekly: json_int(body, "keep_weekly") || current.keep_weekly,
              keep_monthly: json_int(body, "keep_monthly") || current.keep_monthly,
              max_age_days: body.has_key?("max_age_days") ? json_int(body, "max_age_days") : current.max_age_days,
              max_size_gb: body.has_key?("max_size_gb") ? json_int(body, "max_size_gb") : current.max_size_gb,
              drill_interval_days: json_int(body, "drill_interval_days") || current.drill_interval_days,
              custom_timing: custom.call("timing"),
              custom_retention: custom.call("retention"),
              custom_size: custom.call("size_limit"),
            )
            full_every = if custom.call("full_every")
                           body.has_key?("full_every_days") ? json_int(body, "full_every_days") : (current.full_every_days || current.full_every)
                         end
            copy_method = if custom.call("copy")
                            if body.has_key?("copy_method")
                              body["copy_method"].as?(String) || raise BK::ValidationError.new("copy_method must be host or stream")
                            else
                              current.copy_method || BK::ScheduleDefaults.copy_method
                            end
                          end
            schedule.copy_with(full_every_days: full_every, copy_method: copy_method)
          end

          def json_int(body : Hash, key : String) : Int32?
            value = body[key]?
            case value
            when Nil then nil
            when Int64
              raise BK::ValidationError.new("#{key} is out of range") unless Int32::MIN <= value <= Int32::MAX
              value.to_i32
            else raise BK::ValidationError.new("#{key} has to be a whole number#{NULLABLE.includes?(key) ? " or null" : ""}")
            end
          end

          def json_string(body : Hash, key : String) : String?
            body[key]?.try { |value| value.as?(String) }
          end
        end
      end
    end
  end
end
