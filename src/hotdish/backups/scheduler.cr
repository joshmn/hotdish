require "./backups"
require "./store"
require "./due"
require "./service"
require "./s3_targets"
require "./db_backup"
require "./recovery"
require "./local_pipeline"
require "./agent_jobs"

module Hotdish
  module Backups
    module Scheduler
      Log = ::Log.for("backups.scheduler")

      def self.start : Nil
        Backups.recover_on_boot
        AgentJobs.install
        Runtime.every(1.minute, "backups-scheduler") { tick(Time.local) }
      end

      def self.tick(now : Time = Time.local) : Nil
        guarded("schedules") { run_schedules(now) }
        guarded("overdue checks") { check_overdue(now) }
        guarded("storage checks") { check_storage }
        guarded("drills") { run_drills(now) }
        guarded("database backup") { run_database_backup(now) }
      end

      def self.run_schedules(now : Time) : Nil
        ready_vms.each do |vm|
          next if Destinations.selected(vm.id).empty?
          schedule = Store.schedule(vm.id)
          next if schedule.off?
          slot = Due.latest_slot(schedule, now) || next
          next if slot.to_unix < vm.created_at
          next if Store.running_backup?(vm.id)
          next unless Due.due?(schedule, now, Store.runs_since(vm.id, slot.to_unix))
          begin
            Service.backup_now(vm, Audit::Actor.system, "scheduled")
          rescue ex : Error
            Log.warn { "scheduled backup of #{vm.name} didn't start: #{ex.message}" }
          end
        end
      end

      def self.check_overdue(now : Time) : Nil
        hours = Store.alert_threshold("backup_overdue", 24.0)
        drill_grace = Store.alert_threshold("drill_overdue", 7.0)
        ready_vms.each do |vm|
          subject = "vm:#{vm.name}"
          schedule = Store.schedule(vm.id)
          last = Store.latest_success(vm.id).try { |backup| backup.finished_at || backup.started_at }
          since = Store.schedule_changed_at(vm.id) || vm.created_at.to_i64
          unless Store.waiting_backup?(vm.id)
            if Due.overdue?(schedule, now, since, last, (hours * 3600).to_i.seconds)
              message = last ? "#{vm.name} hasn't had a successful backup since #{Time.unix(last).to_local.to_s("%b %-d, %-I:%M %p")}" : "#{vm.name} has never had a successful backup"
              Monitoring::Alerts.fire("backup_overdue", subject, message, vm.host_id)
            else
              Monitoring::Alerts.resolve("backup_overdue", subject)
            end
          end
          passed = Store.last_drill(vm.id, ["passed"]).try(&.started_at)
          if Due.drill_overdue?(schedule.drill_interval_days, now, passed, Store.first_success_at(vm.id), drill_grace)
            Monitoring::Alerts.fire("drill_overdue", subject, "no restore drill of #{vm.name} has passed in over #{schedule.drill_interval_days + drill_grace.to_i} days", vm.host_id)
          else
            Monitoring::Alerts.resolve("drill_overdue", subject)
          end
        end
      end

      STORAGE_ALERT   = "backup_storage_warning"
      STORAGE_SUBJECT = "s3"

      def self.check_storage : Nil
        VMs::Repo.all.each do |vm|
          limit = Store.schedule(vm.id).max_bytes
          next if limit && Store.stored_bytes(vm.id) > limit
          Monitoring::Alerts.resolve(Pruner::SIZE_ALERT, "vm:#{vm.name}")
        end
        warn_gb = ScheduleDefaults.warn_total_gb
        total = Store.total_stored_bytes
        if warn_gb && total > warn_gb.to_i64 * GIB
          where = Destinations.choices.any? { |choice| choice.id != 0 } ? "across all destinations" : "in S3"
          message = "backups use #{ScheduleDefaults.gb_text(total)} #{where}, over the #{ScheduleDefaults.gb_text(warn_gb.to_i64 * GIB)} warning set on Defaults"
          Monitoring::Alerts.fire(STORAGE_ALERT, STORAGE_SUBJECT, message)
        else
          Monitoring::Alerts.resolve(STORAGE_ALERT, STORAGE_SUBJECT)
        end
      end

      def self.run_drills(now : Time) : Nil
        return if Due.in_window?(now.hour, Settings.int("backup.window_start_hour"), Settings.int("backup.window_end_hour"))
        return if Store.running_drills?
        ready_vms.each do |vm|
          next if Destinations.selected(vm.id).empty?
          schedule = Store.schedule(vm.id)
          next unless schedule.drills_enabled?
          last_run = Store.last_drill(vm.id, ["running", "passed", "failed"]).try(&.started_at)
          last_skip = Store.last_drill(vm.id, ["skipped"]).try(&.started_at)
          next unless Due.drill_due?(schedule.drill_interval_days, now, last_run, last_skip, !Store.latest_success(vm.id).nil?)
          next if Jobs::Slots.full?(vm.host_id) || Store.running_backup?(vm.id)
          begin
            Service.run_drill(vm)
          rescue ex : Error
            Log.warn { "drill of #{vm.name} didn't start: #{ex.message}" }
            next
          end
          break
        end
      end

      def self.run_database_backup(now : Time) : Nil
        return unless DbBackup.due?(now)
        DbBackup.enqueue
      end

      private def self.ready_vms : Array(VMs::VM)
        VMs::Repo.all.select { |vm| vm.status == "ready" && Hosts.get?(vm.host_id).try(&.online?) }
      end

      private def self.guarded(name : String, &) : Nil
        yield
      rescue ex
        Log.error(exception: ex) { "scheduler step failed: #{name}" }
      end
    end
  end
end
