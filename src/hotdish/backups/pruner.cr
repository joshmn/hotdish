require "./backups"
require "./store"
require "./retention"
require "./s3_targets"

module Hotdish
  module Backups
    module Pruner
      def self.run(vm_id : Int64, vm_name : String, reporter : Jobs::Reporter) : Nil
        schedule = Store.schedule(vm_id)
        entries = Store.succeeded(vm_id).map { |backup| Retention::Entry.new(backup.id, backup.started_time) }
        doomed = Retention.prune(entries, schedule.keep_daily, schedule.keep_weekly)
        return if doomed.empty?
        clients = {} of Int64 => S3::Client?
        reporter.phase("prune")
        reporter.log("keeping #{entries.size - doomed.size} of #{entries.size} backups of #{vm_name}, pruning the rest")
        doomed.each_with_index do |id, index|
          reporter.check_cancelled!
          backup = Store.backup(id)
          next unless backup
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

      def self.delete(client : S3::Client, backup : Backup, reporter : Jobs::Reporter) : Nil
        unless Naming.valid_prefix?(backup.object_prefix)
          reporter.log("not pruning #{backup.id}, its prefix #{backup.object_prefix.inspect} doesn't look like a backup prefix")
          return
        end
        client.delete(backup.object_prefix + Naming::MANIFEST_OBJECT)
        client.delete_prefix(backup.object_prefix)
        Store.mark_pruned(backup.id)
        reporter.log("pruned #{backup.object_prefix}")
      end
    end
  end
end
