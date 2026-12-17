module Hotdish
  module Web
    module Presenters
      module BackupsPresenter
        class RestoreListing
          def show_filter(raw : String?) : String
            value = raw.try(&.strip.downcase) || "all"
            SHOWS.includes?(value) ? value : "all"
          end

          def restore_points(items : Array(Item), rows : Array(SnapshotsPresenter::Row)) : Array(RestorePoint)
            raw = [] of {Int64, Int32, Item?, SnapshotsPresenter::Row?}
            items.each { |item| raw << {item.taken_at, 0, item, nil} }
            rows.each { |row| raw << {row.snapshot.try(&.created_at) || row.busy.try(&.created_at) || 0_i64, 1, nil, row} }
            ordered = raw.each_with_index.to_a.sort_by { |pair| {-pair[0][0], pair[0][1], pair[1]} }
            ordered.map_with_index { |pair, position| RestorePoint.new(position, pair[0][0], pair[0][2], pair[0][3]) }
          end

          def listing(items : Array(Item), rows : Array(SnapshotsPresenter::Row), show : String? = nil, expanded : Bool = false, now : Time = Time.local, location : Time::Location = Time::Location.local, limit : Int32 = RECENT_LIMIT) : Listing
            chosen = show_filter(show)
            points = restore_points(items, rows)
            matching = points.select { |point| chosen == "all" || (chosen == "backups") == point.backup? }
            shown = expanded ? matching : matching.first(limit)
            days = [] of RestoreDay
            points.each do |point|
              key = Time.unix(point.at).in(location).to_s("%Y-%m-%d")
              if (last = days.last?) && last.key == key
                last.points << point
              else
                days << RestoreDay.new(key, RestoreTime.new.day_label(point.at, now, location), [point])
              end
            end
            Listing.new(days, chosen, shown.map(&.position).to_set, matching.size - shown.size, expanded, points.count(&.backup?), points.count { |point| !point.backup? })
          end

          def keep_note(item : Item, buckets : Hash(Int64, Array(String)), schedule : BK::Schedule, now : Time = Time.local, location : Time::Location = Time::Location.local) : String?
            backup = item.backup || return
            return unless backup.succeeded?
            names = buckets[backup.id]?
            unless names
              return "kept because later backups build on it" if (item.chain.try(&.dependents) || 0) > 0
              return
            end
            start = Time.unix(backup.started_at).in(location)
            today = now.in(location)
            monthly = names.includes?("monthly") && start.to_s("%Y-%m") != today.to_s("%Y-%m")
            weekly = names.includes?("weekly") && start.calendar_week != today.calendar_week
            return unless monthly || weekly
            ends = [] of Time
            ends << start.shift(days: schedule.keep_daily) if names.includes?("daily")
            ends << start.shift(weeks: schedule.keep_weekly) if weekly
            ends << start.shift(months: schedule.keep_monthly) if monthly
            last = ends.max
            if days = schedule.max_age_days
              cap = start.shift(days: days)
              last = cap if cap < last
            end
            stamp = last.year == today.year ? last.to_s("%b %-d") : last.to_s("%b %-d, %Y")
            "#{monthly ? "monthly" : "weekly"}, kept until #{stamp}"
          end

          def keeping_text(schedule : BK::Schedule) : String
            parts = [] of String
            parts << "#{schedule.keep_daily} daily" if schedule.keep_daily > 0
            parts << "#{schedule.keep_weekly} weekly" if schedule.keep_weekly > 0
            parts << "#{schedule.keep_monthly} monthly" if schedule.keep_monthly > 0
            text = parts.empty? ? "Newest only" : parts.join(", ")
            if days = schedule.max_age_days
              text += ", nothing older than #{days == 1 ? "1 day" : "#{days} days"}"
            end
            text
          end

          def timing_short(schedule : BK::Schedule) : String
            ScheduleText.new.timing_text(schedule).chomp('.')
          end

          def drill_summary(drill : BK::Drill?) : {String, String}
            return {"secondary", "Never"} unless drill
            day = Time.unix(drill.started_at).to_local.to_s("%b %-d")
            case drill.status
            when "passed"
              took = drill.duration_ms.try { |millis| ", booted in #{Web.duration(millis // 1000)}" } || ""
              {"success", "#{day}#{took}"}
            when "running"
              {"warning", "Running now"}
            when "failed"
              {"danger", "#{day}, failed"}
            else
              {"secondary", "#{day}, #{drill.status.tr("_", " ")}"}
            end
          end

          def snapshot_text(row : SnapshotsPresenter::Row, taker : String? = nil, host : String? = nil) : {String, String}
            snapshot = row.snapshot
            description = snapshot.try(&.description).presence || row.busy.try(&.description).presence
            who = if row.automatic
                    "automatic"
                  elsif taker && taker != "system"
                    "by #{taker}"
                  else
                    "by hand"
                  end
            size = snapshot && snapshot.disk_bytes > 0 ? Web.bytes(snapshot.disk_bytes) : nil
            place = [size, host.try { |name| "on #{name}" }].compact.join(" ")
            detail = place.empty? ? who : "#{who}, #{place}"
            {description || row.name, detail}
          end
        end
      end
    end
  end
end
