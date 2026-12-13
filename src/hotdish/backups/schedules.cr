require "./store"
require "../audit"
require "../vms/vm"

module Hotdish
  module Backups
    module Schedules
      KEEP_FULL_EVERY = -1

      def self.for_vm(vm_id : Int64) : Schedule
        Store.schedule(vm_id)
      end

      def self.update(vm_id : Int64, frequency : String, hour : Int32, weekday : Int32, keep_daily : Int32, keep_weekly : Int32, drill_interval_days : Int32, actor : Audit::Actor, full_every_days : Int32? = KEEP_FULL_EVERY) : Schedule
        current = Store.schedule(vm_id)
        full_every_days = current.full_every_days if full_every_days == KEEP_FULL_EVERY
        schedule = current.copy_with(frequency: frequency, hour: hour, weekday: weekday, keep_daily: keep_daily, keep_weekly: keep_weekly,
          drill_interval_days: drill_interval_days, full_every_days: full_every_days, custom_timing: true, custom_retention: true)
        save(schedule, actor)
      end

      def self.save(schedule : Schedule, actor : Audit::Actor) : Schedule
        schedule.validate!
        schedule = schedule.resolved
        Store.save_schedule(schedule)
        name = VMs::Repo.find?(schedule.vm_id).try(&.name) || schedule.vm_id.to_s
        Audit.record("backup.schedule", actor, target: "vm:#{name}", details: schedule.audit_details)
        Store.schedule(schedule.vm_id)
      end

      def self.use_defaults(vm_id : Int64, actor : Audit::Actor) : Schedule
        current = Store.schedule(vm_id)
        save(current.copy_with(full_every_days: nil, custom_timing: false, custom_retention: false, custom_size: false, copy_method: nil), actor)
      end
    end
  end
end
