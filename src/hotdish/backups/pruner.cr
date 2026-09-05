require "./backups"
require "./store"
require "./retention"
require "./s3_targets"
require "./chain"
require "./schedule_defaults"

module Hotdish
  module Backups
    module Pruner
      SIZE_ALERT = "backup_size_limit"

      def self.run(vm_id : Int64, vm_name : String, reporter : Jobs::Reporter, now : Time = Time.utc) : Nil
        schedule = Store.schedule(vm_id)
        entries = entries_for(vm_id)
        plan = plan(vm_id, entries, schedule, now)
        size_alert(vm_id, vm_name, schedule, plan)
        doomed = plan.deletions
        return if doomed.empty?
        clients = {} of Int64 => S3::Client?
        reporter.phase("prune")
        reporter.log("keeping #{entries.size - doomed.size} of #{entries.size} backups of #{vm_name}, pruning the rest")
        if limit = schedule.max_bytes
          unless plan.over_size.empty?
            reporter.log("pruning #{plan.over_size.size} more to bring #{vm_name} under its #{ScheduleDefaults.gb_text(limit)} size limit")
          end
        end
        doomed.each_with_index do |id, index|
          reporter.check_cancelled!
          backup = Store.backup(id)
          next unless backup
          unless Store.dependents(backup.id).empty?
            reporter.log("not pruning #{backup.id}, a backup that's being kept builds on it")
            next
          end
          if reading(vm_id).includes?(backup.id)
            reporter.log("not pruning #{backup.id}, a restore or drill is reading it")
            next
          end
          client = clients.fetch(backup.host_id) { clients[backup.host_id] = S3Targets.for_host?(backup.host_id).try { |target| S3::Client.new(target) } }
          unless client
            reporter.log("not pruning #{backup.id}, S3 isn't configured for its host")
            next
          end
          delete(client, backup, reporter)
          reporter.progress("prune", percent: ((index + 1) * 100.0 / doomed.size).round(1))
        end
      rescue ex : S3::Error
        reporter.log("pruning stopped: #{ex.message}")
      end

      def self.entries_for(vm_id : Int64) : Array(Retention::Entry)
        Store.succeeded(vm_id).map { |backup| Retention::Entry.new(backup.id, backup.started_time, backup.size_bytes || 0_i64, backup.parent_id) }
      end

      def self.plan(vm_id : Int64, entries : Array(Retention::Entry), schedule : Schedule, now : Time = Time.utc) : Retention::Plan
        Retention.plan(entries, Retention::Policy.for(schedule), now, Store.running_parent_ids(vm_id) + Store.reading_ids(vm_id))
      end

      def self.reading(vm_id : Int64) : Set(Int64)
        Chain.keep_with_ancestors(Store.reading_ids(vm_id).to_set, Store.parents_for(vm_id))
      end

      def self.doomed(vm_id : Int64, entries : Array(Retention::Entry), schedule : Schedule, now : Time = Time.utc) : Array(Int64)
        parents = Store.parents_for(vm_id)
        linked = entries.map { |entry| entry.parent_id ? entry : entry.copy_with(parent_id: parents[entry.id]?) }
        plan(vm_id, linked, schedule, now).deletions
      end

      def self.size_alert(vm_id : Int64, vm_name : String, schedule : Schedule, plan : Retention::Plan) : Nil
        subject = "vm:#{vm_name}"
        limit = schedule.max_bytes
        if limit && plan.limit_unmet
          host_id = VMs::Repo.find?(vm_id).try(&.host_id)
          Monitoring::Alerts.fire(SIZE_ALERT, subject, size_message(vm_name, plan.kept_bytes, limit), host_id)
        else
          Monitoring::Alerts.resolve(SIZE_ALERT, subject)
        end
      end

      def self.size_message(vm_name : String, stored : Int64, limit : Int64) : String
        "#{vm_name}'s backups use #{ScheduleDefaults.gb_text(stored)}, over its #{ScheduleDefaults.gb_text(limit)} limit, and nothing more can be deleted without breaking a backup you're keeping"
      end

      def self.delete(client : S3::Client, backup : Backup, reporter : Jobs::Reporter) : Nil
        unless Naming.valid_prefix?(backup.object_prefix)
          reporter.log("not pruning #{backup.id}, its prefix #{backup.object_prefix.inspect} doesn't look like a backup prefix")
          return
        end
        dependents = Store.dependents(backup.id)
        unless dependents.empty?
          raise Error.new("#{dependents.size} later #{dependents.size == 1 ? "backup builds" : "backups build"} on this one and can't be restored without it, delete #{dependents.size == 1 ? "that one" : "those"} first")
        end
        client.delete(backup.object_prefix + Naming::MANIFEST_OBJECT)
        client.delete_prefix(backup.object_prefix)
        Store.mark_pruned(backup.id)
        reporter.log("pruned #{backup.object_prefix}")
      end
    end
  end
end
