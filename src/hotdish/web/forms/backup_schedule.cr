require "./backup_schedule/schedule_form"
require "./backup_schedule/schedule_json_input"
require "./backup_schedule/schedule_json"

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
          ScheduleForm.new.full_every_field(form)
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
          ScheduleForm.new.schedule_from_form(form, current)
        end

        def blank_int(raw : String, key : String) : Int32?
          ScheduleForm.new.blank_int(raw, key)
        end

        def schedule_from_json(body : Hash, current : BK::Schedule) : BK::Schedule
          ScheduleJsonInput.new.schedule_from_json(body, current)
        end

        def json_int(body : Hash, key : String) : Int32?
          ScheduleJsonInput.new.json_int(body, key)
        end

        def host_ref(raw : String?) : Int64?
          value = raw.try(&.strip).presence || return
          return value.to_i64 if value.to_i64?
          Hotdish.db.reader.query_one?("SELECT id FROM hosts WHERE name = ?", value, as: Int64) || raise BK::ValidationError.new("no host named #{value}")
        end

        def schedule_json(schedule : BK::Schedule) : Hash(String, (Int32 | Int64 | String | Hash(String, Bool))?)
          ScheduleJson.new.schedule_json(schedule)
        end

        def form_address(form : HTTP::Params) : String?
          mode = form["address_mode"]?
          return if mode == "auto"
          value = form["address"]?.try(&.strip).presence
          raise BK::ValidationError.new("choose an address, or let it use the next free one") if mode == "pick" && value.nil?
          value
        end

        def json_string(body : Hash, key : String) : String?
          ScheduleJsonInput.new.json_string(body, key)
        end

        def int(form : HTTP::Params, key : String, default : Int32) : Int32
          ScheduleForm.new.int(form, key, default)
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
