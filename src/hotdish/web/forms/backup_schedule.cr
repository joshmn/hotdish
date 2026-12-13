require "json"
require "uri"
require "../../backups/service"
require "../../backups/scheduler"
require "../../backups/pruner"
require "../presenters/backups_presenter"
require "../presenters/backup_usage"
require "../presenters/job_text"
require "../presenters/job_subjects"

module Hotdish
  module Web
    module Forms
      module BackupSchedule
        extend self

        alias BK = ::Hotdish::Backups

        def full_every_field(form : HTTP::Params) : Int32?
          raw = form["full_every_days"]?
          return BK::Schedules::KEEP_FULL_EVERY if raw.nil?
          text = raw.strip
          return if text.empty?
          text.to_i? || raise BK::ValidationError.new("full backup interval has to be a number of days, or blank to use the default")
        end

        GROUP_FIELDS = {
          "timing"     => ["frequency", "hour", "weekday"],
          "retention"  => ["keep_daily", "keep_weekly", "keep_monthly", "max_age_days"],
          "size_limit" => ["max_size_gb"],
          "full_every" => ["full_every_days"],
          "copy"       => ["copy_method"],
        }

        NULLABLE = {"max_age_days", "max_size_gb", "full_every_days"}

        FIELD_LABELS = {
          "max_age_days"        => "age limit has to be a number of days, or blank for no limit",
          "max_size_gb"         => "space limit has to be a number of GB, or blank for no limit",
          "hour"                => "hour has to be a whole number from 0 to 23",
          "weekday"             => "day of the week has to be picked from the list",
          "keep_daily"          => "daily backups to keep has to be a whole number",
          "keep_weekly"         => "weekly backups to keep has to be a whole number",
          "keep_monthly"        => "monthly backups to keep has to be a whole number",
          "drill_interval_days" => "days between restore drills has to be a whole number",
        }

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

        def host_ref(raw : String?) : Int64?
          value = raw.try(&.strip).presence || return
          return value.to_i64 if value.to_i64?
          Hotdish.db.reader.query_one?("SELECT id FROM hosts WHERE name = ?", value, as: Int64) || raise BK::ValidationError.new("no host named #{value}")
        end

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

        def form_address(form : HTTP::Params) : String?
          mode = form["address_mode"]?
          return if mode == "auto"
          value = form["address"]?.try(&.strip).presence
          raise BK::ValidationError.new("choose an address, or let it use the next free one") if mode == "pick" && value.nil?
          value
        end

        def json_string(body : Hash, key : String) : String?
          body[key]?.try { |value| value.as?(String) }
        end

        def int(form : HTTP::Params, key : String, default : Int32) : Int32
          raw = form[key]?
          return default if raw.nil?
          blank_int(raw, key) || default
        end

        def safe_return(path : String?, fallback : String = "/backups") : String
          return fallback unless path
          return fallback if path.starts_with?("//") || path.includes?('\\') || path.includes?("://")
          path.starts_with?("/backups") || path.starts_with?("/vms/") ? path : fallback
        end
      end
    end
  end
end
