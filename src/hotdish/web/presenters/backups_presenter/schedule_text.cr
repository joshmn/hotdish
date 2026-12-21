module Hotdish
  module Web
    module Presenters
      module BackupsPresenter
        class ScheduleText
          def timing_text(schedule : BK::Schedule) : String
            return "Scheduled backups are off." if schedule.off?
            hour = "#{schedule.hour.to_s.rjust(2, '0')}:00"
            schedule.weekly? ? "Every #{BK::Schedule::WEEKDAYS[schedule.weekday]} at #{hour}." : "Every day at #{hour}."
          end

          def retention_text(schedule : BK::Schedule) : String
            spans = [] of String
            spans << count_text(schedule.keep_daily, "day")
            spans << count_text(schedule.keep_weekly, "week") if schedule.keep_weekly > 0
            spans << count_text(schedule.keep_monthly, "month") if schedule.keep_monthly > 0
            joined = spans.size == 1 ? spans.first : "#{spans[0...-1].join(", ")} and #{spans.last}"
            text = "Keeps the newest backup, plus the newest from each of the last #{joined} that have one."
            if days = schedule.max_age_days
              text += " Anything older than #{days == 1 ? "1 day" : "#{days} days"} is deleted, except the newest."
            end
            text
          end

          def count_text(count : Int32, unit : String) : String
            count == 1 ? "1 #{unit}" : "#{count} #{unit}s"
          end

          def size_text(schedule : BK::Schedule, stored : Int64? = nil) : String
            now = stored ? " Using #{BK::ScheduleDefaults.gb_text(stored)} now." : ""
            limit = schedule.max_bytes
            return "No space limit.#{now}" unless limit
            "Capped at #{BK::ScheduleDefaults.gb_text(limit)} across all destinations.#{now}"
          end

          def schedule_groups(schedule : BK::Schedule, stored : Int64? = nil) : Array(Group)
            [
              Group.new("timing", "When", timing_text(schedule), schedule.uses_defaults?("timing")),
              Group.new("retention", "What to keep", retention_text(schedule), schedule.uses_defaults?("retention")),
              Group.new("size_limit", "Space limit", size_text(schedule, stored), schedule.uses_defaults?("size_limit")),
              Group.new("full_every", "Full copies", full_every_text(schedule), schedule.uses_defaults?("full_every")),
              Group.new("copy", "Upload", copy_text(schedule), schedule.uses_defaults?("copy")),
            ]
          end

          def needs_text(chain : ChainInfo) : String
            base = chain.base_at.try { |at| Time.unix(at).to_local.to_s("%b %-d, %Y %H:%M") } || "earlier"
            return "Builds on the full backup from #{base}." if chain.earlier <= 1
            between = chain.earlier - 1
            "Builds on the full backup from #{base} and the #{between == 1 ? "backup" : "#{between} backups"} after it."
          end

          def full_every_text(schedule : BK::Schedule) : String
            days = schedule.full_every
            return "Every backup is a full copy." if days <= 0
            every = days == 1 ? "every day" : "every #{days} days"
            "A full copy #{every}, with changes only in between."
          end

          def copy_text(schedule : BK::Schedule) : String
            schedule.stream? ? "Streams directly to storage." : "Copies on the host first, then uploads."
          end

          def drill_text(schedule : BK::Schedule) : String
            return "Restore drills are off." unless schedule.drills_enabled?
            every = schedule.drill_interval_days == 1 ? "every day" : "every #{schedule.drill_interval_days} days"
            "Restore drills run #{every}."
          end

          def sentence(message : String?, fallback : String) : String
            text = (message || "").strip
            VMPresenter.sentence(text.empty? ? fallback : text)
          end
        end
      end
    end
  end
end
