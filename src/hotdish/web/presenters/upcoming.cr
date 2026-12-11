require "../../backups/store"
require "../../backups/due"
require "../../backups/s3_targets"
require "../../snapshots/due"
require "../../snapshots/policy"
require "../../snapshots/store"
require "../../vms/restarts"

module Hotdish
  module Web
    module Presenters
      module Upcoming
        WINDOW     = 24.hours
        GROUP_FROM = 20

        LABELS = {"backup" => "Backup", "drill" => "Restore drill", "snapshot" => "Automatic snapshot", "restart" => "Restart"}

        record Item, at : Time, kind : String, vm_id : Int64, vm_name : String, host_id : Int64, host_name : String, note : String? = nil do
          def label : String
            LABELS[kind]? || kind
          end
        end

        def self.items(now : Time = Time.local) : Array(Item)
          limit = now + WINDOW
          hosts = Hotdish.db.reader.query_all("SELECT id, name FROM hosts", as: {Int64, String}).to_h
          defaults = Snapshots::Policy.defaults
          found = [] of Item
          restarts = VMs::Restarts.all.select { |entry| entry.run_at <= limit.to_unix }.to_h { |entry| {entry.vm_id, entry} }
          VMs::Repo.all.each do |vm|
            next unless vm.status == "ready"
            host_name = hosts[vm.host_id]? || "host #{vm.host_id}"
            add = ->(at : Time, kind : String, note : String?) { found << Item.new(at, kind, vm.id, vm.name, vm.host_id, host_name, note); nil }
            if Backups::S3Targets.configured?(vm.host_id)
              schedule = Backups::Store.schedule(vm.id)
              backups(vm, schedule, now, limit).each { |(at, note)| add.call(at, "backup", note) }
              drill(vm, schedule, now, limit).try { |(at, note)| add.call(at, "drill", note) }
            end
            snapshots(vm, Snapshots::Policy.override(vm.id).apply(defaults), now, limit).each { |(at, note)| add.call(at, "snapshot", note) }
            restarts[vm.id]?.try do |entry|
              at = Time.unix(entry.run_at).in(now.location)
              add.call(at < now ? now : at, "restart", entry.last_error || "Set by #{entry.actor}. Skipped if no restart is pending by then")
            end
          end
          found.sort_by { |item| {item.at.to_unix, item.vm_name, item.kind} }
        end

        def self.backups(vm : VMs::VM, schedule : Backups::Schedule, now : Time, limit : Time) : Array({Time, String?})
          result = [] of {Time, String?}
          return result if schedule.off?
          if latest = Backups::Due.latest_slot(schedule, now)
            if latest.to_unix >= vm.created_at && !Backups::Store.running_backup?(vm.id)
              runs = Backups::Store.runs_since(vm.id, latest.to_unix)
              if Backups::Due.slot_due?(latest, now, runs)
                result << {now, "Due now, starts within a minute"}
              elsif retry = backup_retry(runs, latest)
                result << {retry, "Tries again after a failed backup"} if retry <= limit
              end
            end
          end
          slot = Backups::Due.next_slot(schedule, now)
          while slot && slot <= limit
            result << {slot, nil}
            slot = Backups::Due.next_slot(schedule, slot)
          end
          result
        end

        def self.drill(vm : VMs::VM, schedule : Backups::Schedule, now : Time, limit : Time) : {Time, String?}?
          return nil unless schedule.drills_enabled?
          return nil if Backups::Store.running_drill?(vm.id)
          return nil unless Backups::Store.latest_success(vm.id)
          last_run = Backups::Store.last_drill(vm.id, ["running", "passed", "failed"]).try(&.started_at)
          last_skip = Backups::Store.last_drill(vm.id, ["skipped"]).try(&.started_at)
          candidates = [now.to_unix]
          last_run.try { |at| candidates << at + schedule.drill_interval_days.to_i64 * 86_400 }
          last_skip.try { |at| candidates << at + 86_400 }
          at = Time.unix(candidates.max).in(now.location)
          window_start = Settings.int("backup.window_start_hour")
          window_end = Settings.int("backup.window_end_hour")
          if Backups::Due.in_window?(at.hour, window_start, window_end)
            at = Time.local(at.year, at.month, at.day, at.hour, 0, 0, location: at.location)
            24.times do
              break unless Backups::Due.in_window?(at.hour, window_start, window_end)
              at += 1.hour
            end
          end
          return nil if at > limit
          return nil unless Backups::Due.drill_due?(schedule.drill_interval_days, at, last_run, last_skip, true)
          {at, "Drills run one at a time, outside the backup window, so this one may start later"}
        end

        def self.snapshots(vm : VMs::VM, schedule : Snapshots::Schedule, now : Time, limit : Time) : Array({Time, String?})
          result = [] of {Time, String?}
          return result if schedule.off?
          note = schedule.running_only ? "Only if the VM is running" : nil
          if latest = Snapshots::Due.latest_slot(schedule, now)
            runs = Snapshots::Store.runs(vm.id, latest.to_unix)
            if Snapshots::Due.due?(schedule, now, runs)
              result << {now, "Due now, starts within a minute"}
            end
          end
          slot = Snapshots::Due.next_slot(schedule, now)
          while slot && slot <= limit
            result << {slot, note}
            slot = Snapshots::Due.next_slot(schedule, slot)
          end
          result
        end

        def self.grouped?(items : Array(Item)) : Bool
          items.size > GROUP_FROM
        end

        def self.hour_label(at : Time, now : Time = Time.local) : String
          "#{day_label(at, now)}, #{at.to_s("%l %P").strip}"
        end

        def self.time_label(at : Time, now : Time = Time.local) : String
          "#{day_label(at, now)}, #{at.to_s("%l:%M %P").strip}"
        end

        def self.day_label(at : Time, now : Time) : String
          today = Time.local(now.year, now.month, now.day, location: now.location)
          day = Time.local(at.year, at.month, at.day, location: at.location)
          case (day - today).days
          when 0 then "Today"
          when 1 then "Tomorrow"
          else        at.to_s("%b %-d")
          end
        end

        def self.zone_label(now : Time = Time.local) : String
          "#{now.zone.name} (UTC#{now.to_s("%:z")})"
        end

        private def self.backup_retry(runs : Array(Backups::Due::Run), slot : Time) : Time?
          in_slot = runs.select { |run| run.started_at >= slot.to_unix }
          return nil if in_slot.empty? || in_slot.any? { |run| run.status != "failed" }
          return nil if in_slot.size >= Backups::Due::MAX_ATTEMPTS
          last = in_slot.max_of { |run| run.finished_at || run.started_at }
          Time.unix(last + Backups::Due::RETRY_AFTER.total_seconds.to_i64).in(slot.location)
        end
      end
    end
  end
end
