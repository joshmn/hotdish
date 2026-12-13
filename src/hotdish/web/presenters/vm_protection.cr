require "./backups_presenter"
require "./backup_restore"

module Hotdish
  module Web
    module Presenters
      class VMProtection
        getter frequencies : Array(String) = Hotdish::Backups::Schedule::FREQUENCIES.to_a
        getter weekdays : Array(String) = Hotdish::Backups::Schedule::WEEKDAYS.to_a
        getter daily_max : Int32 = Hotdish::Backups::ScheduleDefaults::KEEP_DAILY_MAX
        getter weekly_max : Int32 = Hotdish::Backups::ScheduleDefaults::KEEP_WEEKLY_MAX
        getter monthly_max : Int32 = Hotdish::Backups::ScheduleDefaults::KEEP_MONTHLY_MAX
        getter age_max : Int32 = Hotdish::Backups::ScheduleDefaults::MAX_AGE_MAX
        getter size_max : Int32 = Hotdish::Backups::ScheduleDefaults::SIZE_GB_MAX
        getter full_every_max : Int32 = Hotdish::Backups::Schedule::FULL_EVERY_MAX
        getter listing : BackupsPresenter::Listing
        getter selected_id : Int64?
        getter panel : BackupsPresenter::RestorePanel?
        getter restore : BackupRestore?
        getter retry_notes : Hash(Int64, String)
        getter notes : Hash(Int64, Array(String))
        getter targets : Hash(Int64, BackupsPresenter::RestoreTarget)
        getter snapshots : Hash(String, {String, String})
        getter drill_kind : String
        getter drill_text : String
        getter failure_error : String
        getter full_every : Int32
        getter default_full_every : String
        getter default_copy : String
        getter? streams : Bool
        getter schedule_defaults : Hotdish::Backups::Schedule
        getter schedule_drills : Array(Hotdish::Backups::Drill)
        getter schedule_groups : Array(BackupsPresenter::Group)
        getter can_create : Bool
        getter full : Bool
        getter busy : Bool

        def initialize(page : VmPage, query : HTTP::Params)
          tab = page.backups_tab.not_nil!
          @can_create = tab.readiness.ready? && !tab.busy?
          @busy = !page.active_job.nil?
          @full = page.snapshots.size >= Hotdish::Snapshots::Service::MAX_PER_VM
          @retry_notes, retried = BackupsPresenter.retry_notes(tab.items)
          items = tab.items.reject { |entry| entry.backup.try { |found| retried.includes?(found.id) } || false }
          @listing = BackupsPresenter.listing(items, page.snapshot_rows, query["show"]?, query["older"]? == "1")
          selected = tab.item_for(query["restore"]?.try(&.to_i64?))
          selected = nil if selected && !selected.restorable?
          @selected_id = selected.try(&.backup).try(&.id)
          @panel = (selected || tab.default_restore_item).try { |picked| tab.panel(picked, !selected.nil?) }
          @restore = @panel.try { |panel| BackupRestore.build(panel) }
          @drill_kind, @drill_text = BackupsPresenter.drill_summary(tab.last_drill)
          @drill_text = "Off" if tab.last_drill.nil? && !tab.schedule.drills_enabled?
          @failure_error = page.snapshot_failure.try { |failure| VMPresenter.sentence(failure.error) } || ""
          @schedule_defaults = Hotdish::Backups::Schedule.default(page.vm.id)
          @full_every = tab.schedule.full_every
          @default_full_every = BackupsPresenter.full_every_text(@schedule_defaults)
          @streams = tab.schedule.stream?
          @default_copy = BackupsPresenter.copy_text(@schedule_defaults)
          @schedule_drills = Hotdish::Backups::Service.drills(page.vm.id).first(5)
          @schedule_groups = BackupsPresenter.schedule_groups(tab.schedule, tab.stored_bytes)
          takers = SnapshotsPresenter.takers(page.vm.id)
          @snapshots = page.snapshot_rows.to_h { |row| {row.name, BackupsPresenter.snapshot_text(row, takers[row.name]?, page.host_name)} }
          @targets = {} of Int64 => BackupsPresenter::RestoreTarget
          @notes = {} of Int64 => Array(String)
          buckets = tab.buckets
          noted_chains = Set(Int64).new
          @listing.days.each do |day|
            day.points.each do |point|
              next unless item = point.backup
              next unless stored = item.backup
              if item.restorable? && (target = tab.target(item))
                @targets[stored.id] = target
              end
              next unless stored.succeeded? && !item.running?
              notes = [] of String
              notes << "taken by hand" if stored.kind == "manual"
              chain = item.chain
              retry_note = @retry_notes[stored.id]?
              if chain && !chain.full && !chain.broken && (base_at = chain.base_at) && !retry_note && !noted_chains.includes?(base_at)
                noted_chains << base_at
                notes << "on top of the #{chain.base_date} full copy"
              elsif chain && !chain.full && (base_at = chain.base_at)
                noted_chains << base_at
              end
              if keep = BackupsPresenter.keep_note(item, buckets, tab.schedule)
                notes << keep
              end
              @notes[stored.id] = notes
            end
          end
        end
      end
    end
  end
end
