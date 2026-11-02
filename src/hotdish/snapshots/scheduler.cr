require "../vms/service"
require "../vms/moving"
require "../vms/locks"
require "./errors"
require "./schedule"
require "./policy"
require "./due"
require "./retention"
require "./store"
require "./service"

module Hotdish
  module Snapshots
    module Scheduler
      Log = ::Log.for("snapshots.scheduler")

      SWEEP_EVERY = 1.hour
      ACTOR       = Audit::Actor.new("schedule")

      record Skip, reason : String, final : Bool

      record Task, vm : VMs::VM, schedule : Schedule, slot : Time?

      class_property poll_interval : Time::Span = 1.second
      class_property job_timeout : Time::Span = 7.hours

      @@working = Set(Int64).new
      @@swept = {} of Int64 => Int64
      @@mutex = Mutex.new

      def self.start : Nil
        Store.interrupted!
        Runtime.every(1.minute, "snapshots-scheduler") { tick(Time.local) }
      end

      def self.reset! : Nil
        @@mutex.synchronize do
          @@working.clear
          @@swept.clear
        end
      end

      def self.tick(now : Time = Time.local, inline : Bool = false) : Nil
        Store.prune_runs(now.to_unix)
        tasks_by_host(now).each do |host_id, tasks|
          next unless claim(host_id)
          if inline
            work(host_id, tasks, now)
          else
            spawn(name: "snapshots-#{host_id}") { work(host_id, tasks, now) }
          end
        end
      end

      def self.tasks_by_host(now : Time) : Hash(Int64, Array(Task))
        grouped = {} of Int64 => Array(Task)
        defaults = Policy.defaults
        VMs::Repo.all.each do |vm|
          next unless vm.status == "ready"
          schedule = Policy.override(vm.id).apply(defaults)
          slot = Due.latest_slot(schedule, now)
          if slot && slot.to_unix >= vm.created_at && Due.due?(schedule, now, Store.runs(vm.id, slot.to_unix))
            (grouped[vm.host_id] ||= [] of Task) << Task.new(vm, schedule, slot)
          elsif sweep_due?(vm, schedule, now)
            (grouped[vm.host_id] ||= [] of Task) << Task.new(vm, schedule, nil)
          end
        end
        grouped
      end

      def self.sweep_due?(vm : VMs::VM, schedule : Schedule, now : Time) : Bool
        return false if schedule.off? && Store.autos(vm.id).empty? && schedule.max_bytes.nil?
        last = @@mutex.synchronize { @@swept[vm.id]? }
        last.nil? || now.to_unix - last >= SWEEP_EVERY.total_seconds.to_i64
      end

      def self.work(host_id : Int64, tasks : Array(Task), now : Time) : Nil
        tasks.each do |task|
          break if Runtime.stopping?
          begin
            if slot = task.slot
              take(task.vm, task.schedule, slot, now)
            end
            sweep(task.vm, task.schedule, now)
          rescue error
            Log.error(exception: error) { "snapshot schedule for #{task.vm.name} failed" }
          end
        end
      ensure
        @@mutex.synchronize { @@working.delete(host_id) }
      end

      def self.take(vm : VMs::VM, schedule : Schedule, slot : Time, now : Time) : Bool
        current = VMs::Repo.find?(vm.id) || return false
        if skip = skip_reason(current, schedule)
          record_skip(current, slot, skip, now)
          return false
        end
        host = VMs::Service.host_for(current)
        if full = make_room(current, host)
          record_skip(current, slot, full, now)
          return false
        end
        run_id = Store.start_run(current.id, slot.to_unix, now.to_unix)
        begin
          created = Service.create(current, description(schedule), ACTOR, automatic: true)
          status, error = wait(created.job_id)
          Store.finish_run(run_id, status == "succeeded" ? "succeeded" : "failed", created.name, error, created.job_id)
          if status == "succeeded"
            Log.info { "took #{created.name} of #{current.name} for its schedule" }
            true
          else
            Log.warn { "scheduled snapshot of #{current.name} didn't work: #{error || status}" }
            false
          end
        rescue error : VMs::Error | Host::Error
          Store.finish_run(run_id, "failed", nil, error.message, nil)
          Log.warn { "scheduled snapshot of #{current.name} didn't start: #{error.message}" }
          false
        end
      end

      def self.description(schedule : Schedule) : String
        case schedule.frequency
        when "hourly" then "Automatic, hourly"
        when "weekly" then "Automatic, weekly"
        else               "Automatic, daily"
        end
      end

      def self.skip_reason(vm : VMs::VM, schedule : Schedule) : Skip?
        host = Hosts.get?(vm.host_id)
        return Skip.new("its host is offline", false) unless host && host.online?
        return Skip.new("it's moving to another host", false) if VMs::Moving.active?(vm.id)
        if job = Store.active_job(vm.id)
          return Skip.new(busy_reason(job.kind), false)
        end
        return Skip.new(busy_reason("backup"), false) if Store.running_backup?(vm.id)
        return Skip.new("another job is running on it", false) if VMs::Locks.busy?(vm.host_id, vm.name)
        begin
          if schedule.running_only
            domain = host.domain(vm.name)
            return Skip.new("its host can't find it", false) unless domain
            return Skip.new("it isn't running, and the schedule only takes snapshots while the VM is running", true) unless domain.state.up?
          end
          disk_check(host)
        rescue error : Host::Error
          Skip.new("its host didn't answer: #{error.message}", false)
        end
      end

      def self.busy_reason(kind : String) : String
        case kind
        when "backup", "restore", "drill"            then "a backup or restore is running on it"
        when "vm.move"                               then "it's moving to another host"
        when .starts_with?("snapshot.")              then "another snapshot job is running on it"
        when .includes?("rescue")                    then "it's booted into rescue mode"
        when "vm.create", "vm.reinstall", "vm.reset" then "it's being set up"
        else                                              "another job (#{kind}) is running on it"
        end
      end

      def self.disk_check(host : Host) : Skip?
        capacity = host.capacity
        subject = "host:#{host.name}"
        floor = Settings.float("capacity.disk_min_free_percent")
        total = capacity.disk_total_bytes
        return if total <= 0
        free = capacity.disk_free_bytes * 100.0 / total
        if free < floor
          Monitoring::Alerts.fire("snapshot_disk_low", subject, "Automatic snapshots on #{host.name} are paused. Its disk is #{number(free)}% free, under the #{number(floor)}% minimum. Free up space or delete old snapshots.", host.id)
          return Skip.new("its host's disk is #{number(free)}% free, under the #{number(floor)}% minimum", false)
        end
        Monitoring::Alerts.resolve("snapshot_disk_low", subject)
        nil
      end

      def self.record_skip(vm : VMs::VM, slot : Time, skip : Skip, now : Time) : Nil
        fresh = Store.skip(vm.id, slot.to_unix, skip.reason, skip.final, now.to_unix)
        Log.info { "skipped the scheduled snapshot of #{vm.name}: #{skip.reason}" } if fresh
      end

      def self.make_room(vm : VMs::VM, host : Host) : Skip?
        list = host.list_snapshots(vm.name)
        return if list.size < Service::MAX_PER_VM
        victim = Retention.room(items(vm, list), Service::MAX_PER_VM)
        unless victim
          return Skip.new("it already has #{Service::MAX_PER_VM} snapshots, all taken by hand, so Hot Dish has none it can delete to make room. Delete one on its Protect tab", true)
        end
        Log.info { "deleting #{victim.name} of #{vm.name} to make room for the next scheduled snapshot" }
        return if delete(vm, victim.name)
        Skip.new("it already has #{Service::MAX_PER_VM} snapshots and Hot Dish couldn't delete the oldest automatic one to make room", false)
      end

      def self.sweep(vm : VMs::VM, schedule : Schedule, now : Time) : Nil
        @@mutex.synchronize { @@swept[vm.id] = now.to_unix }
        current = VMs::Repo.find?(vm.id) || return
        host = Hosts.get?(current.host_id)
        return unless host && host.online?
        (Service::MAX_PER_VM + 1).times do
          return if VMs::Moving.active?(current.id) || Store.active_job(current.id) || Store.running_backup?(current.id) || VMs::Locks.busy?(current.host_id, current.name)
          list = host.list_snapshots(current.name)
          Store.forget_missing(current.id, list.map(&.name))
          plan = Retention.plan(items(current, list), schedule.keep, schedule.max_age, schedule.max_bytes, now.to_unix)
          victim = plan.deletions.first?
          unless victim
            alert_space(current, plan)
            return
          end
          Log.info { "deleting #{victim.item.name} of #{current.name}: #{reason_text(victim.reason)}" }
          return unless delete(current, victim.item.name)
        end
      rescue error : Host::Error | VMs::Error
        Log.warn { "couldn't clean up the automatic snapshots of #{vm.name}: #{error.message}" }
      end

      def self.alert_space(vm : VMs::VM, plan : Retention::Plan) : Nil
        subject = "vm:#{vm.name}"
        limit = plan.limit_bytes
        unless limit && plan.over?
          Monitoring::Alerts.resolve("snapshot_space", subject)
          return
        end
        used = gb(plan.total_bytes)
        cap = gb(limit)
        message = if plan.left.none?(&.automatic)
                    "#{vm.name}'s snapshots use #{used} GB, over its #{cap} GB limit, and all of them were taken by hand. Hot Dish never deletes those on its own. Delete some on the VM's Protect tab."
                  else
                    "#{vm.name}'s snapshots use #{used} GB, over its #{cap} GB limit. The oldest snapshot was taken by hand and Hot Dish never deletes those on its own, so deleting newer automatic ones wouldn't get under the limit. Delete the old one on the VM's Protect tab."
                  end
        Monitoring::Alerts.fire("snapshot_space", subject, message, vm.host_id)
      end

      def self.reason_text(reason : String) : String
        case reason
        when "keep" then "it's past the number to keep"
        when "age"  then "it's past the age limit"
        else             "the snapshots are over their space limit"
        end
      end

      def self.items(vm : VMs::VM, list : Array(HostTypes::SnapshotInfo)) : Array(Retention::Item)
        autos = Store.autos(vm.id)
        list.map { |info| Retention::Item.new(info.name, info.created_at, info.disk_bytes, autos.includes?(info.name)) }
      end

      def self.delete(vm : VMs::VM, snapshot : String) : Bool
        job_id = Service.delete(vm, snapshot, ACTOR)
        status, error = wait(job_id)
        return true if status == "succeeded"
        Log.warn { "couldn't delete #{snapshot} of #{vm.name}: #{error || status}" }
        false
      rescue error : VMs::Error | Host::Error
        Log.warn { "couldn't delete #{snapshot} of #{vm.name}: #{error.message}" }
        false
      end

      def self.wait(job_id : Int64) : {String, String?}
        deadline = Time.instant + job_timeout
        loop do
          job = Jobs.find(job_id)
          return {"failed", "the job is gone"} unless job
          return {job.status, job.error} if job.finished?
          return {"failed", "gave up waiting for the job to finish"} if Time.instant > deadline || Runtime.stopping?
          sleep poll_interval
        end
      end

      private def self.claim(host_id : Int64) : Bool
        @@mutex.synchronize do
          next false if @@working.includes?(host_id)
          @@working << host_id
          true
        end
      end

      private def self.gb(bytes : Int64) : String
        number(bytes / Schedule::GIB.to_f)
      end

      private def self.number(value : Float64) : String
        value.round(1).to_s.chomp(".0")
      end
    end
  end
end
