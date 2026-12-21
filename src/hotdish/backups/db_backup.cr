require "file_utils"
require "./backups"
require "./naming"
require "./store"
require "./transfer"

module Hotdish
  module Backups
    module DbBackup
      def self.slot(now : Time) : Time
        hour = Settings.int("db_backup.hour").clamp(0, 23)
        Time.local(now.year, now.month, now.day, hour, 0, 0, location: now.location)
      end

      def self.due?(now : Time) : Bool
        slot = slot(now)
        return false if now < slot
        runs = Store.database_runs_since(slot.to_unix)
        if Destinations.selected.empty?
          if snapshot = local_snapshot_after(slot.to_unix)
            runs << Due::Run.new(snapshot, nil, "succeeded")
          end
        end
        Due.slot_due?(slot, now, runs)
      end

      def self.enqueue(actor : Audit::Actor = Audit::Actor.system) : Int64?
        targets = Destinations.selected.map { |id| Destinations.resolve(id) }
        now = Time.utc
        host_id = Hotdish.db.reader.query_one?("SELECT id FROM hosts ORDER BY id LIMIT 1", as: Int64)
        unless host_id
          spawn(name: "db-backup") { run_unattended(actor, now) }
          return nil
        end
        row_id = targets.empty? ? nil : Store.insert_backup(host_id, nil, "_hotdish", "database", Naming.db_key(Destinations.prefix(targets), now), targets)
        subject = row_id.try { |id| Store.backup(id) }.try { |row| Jobs::Subject.backup(row.id, row.vm_name, row.started_at) }
        Jobs.enqueue("db_backup", host_id: host_id, actor: actor, params: {"s3" => (!targets.empty?).to_s}, subject: subject) do |reporter|
          run(row_id, actor, reporter, now)
        end
      end

      def self.run_unattended(actor : Audit::Actor, now : Time) : Nil
        reporter = Jobs::MemoryReporter.new
        run(nil, actor, reporter, now)
        reporter.lines.each { |line| Log.info { line } }
      rescue ex
        Log.error(exception: ex) { "the database backup failed, and there was no host to record it against" }
      end

      def self.run(row_id : Int64?, actor : Audit::Actor, reporter : Jobs::Reporter, now : Time = Time.utc) : Nil
        started = Time.instant
        Dir.mkdir_p(Paths.database_backups)
        local = File.join(Paths.database_backups, Naming.db_local_name(now))
        begin
          reporter.phase("snapshot")
          File.chmod(Paths.database_backups, 0o700)
          File.delete?(local)
          snapshot(local)
          prune_local(Settings.int("db_backup.keep"))
          targets = (row_id ? Copies.ids(row_id) : Destinations.selected).map { |id| Destinations.resolve(id) }
          if targets.empty?
            reporter.log("no backup destinations are configured, so only the local snapshot was kept")
            return
          end
          upload(row_id, targets, local, now, started, reporter)
          Audit.record("backup.database", actor, target: "controller", details: {"file" => File.basename(local)})
          if warning = row_id.try { |id| Copies.warning(id) }
            Monitoring::Alerts.fire("backup_failed", "controller:db", warning)
          else
            Monitoring::Alerts.resolve("backup_failed", "controller:db")
          end
        rescue ex
          if row_id
            Store.fail_backup(row_id, ex.is_a?(Jobs::Cancelled) ? "cancelled" : "failed", ex.message)
          end
          unless ex.is_a?(Jobs::Cancelled)
            Monitoring::Alerts.fire("backup_failed", "controller:db", "the database backup failed: #{ex.message}")
            Audit.record("backup.database", actor, target: "controller", details: {"error" => ex.message.to_s}, result: Audit::Result::Failed)
          end
          raise ex
        end
      end

      def self.snapshot(destination : String) : Nil
        previous = LibC.umask(0o077)
        begin
          Hotdish.db.vacuum_into(destination)
        ensure
          LibC.umask(previous)
        end
        File.chmod(destination, 0o600)
      end

      def self.prune_local(keep : Int32) : Nil
        files = local_snapshots
        return if files.size <= keep
        files.first(files.size - keep).each { |path| File.delete?(path) }
      end

      def self.local_snapshots : Array(String)
        return [] of String unless Dir.exists?(Paths.database_backups)
        Dir.glob(File.join(Paths.database_backups, "hotdish-*.db")).sort
      end

      def self.local_snapshot_after(since : Int64) : Int64?
        local_snapshots.compact_map do |path|
          stamp = File.basename(path).lchop("hotdish-").rchop(".db")
          Naming.parse_timestamp(stamp).try(&.to_unix)
        end.select { |unix| unix >= since }.max?
      end

      private def self.upload(row_id : Int64?, targets : Array(HostTypes::BackupTarget), local : String, now : Time, started : Time::Instant, reporter : Jobs::Reporter) : Nil
        mirrors = Mirrors.new(targets, reporter)
        prefix = Destinations.prefix(targets)
        key = Naming.db_key(prefix, now)
        reporter.phase("upload")
        uploaded = Transfer.upload_file(mirrors, local, key, Keys.age_recipient, reporter).upload
        mirrors.verify(key, uploaded.bytes)
        if row_id
          result = HostTypes::BackupResult.new(key, uploaded.bytes, uploaded.sha256, (Time.instant - started).total_milliseconds.to_i64, {key: key}.to_json, mirrors.copies)
          Store.succeed_backup(row_id, result)
        end
        reporter.log("database backup uploaded to #{key}")
        mirrors.stores.zip(mirrors.copies).each do |client, copy|
          prune_remote(client, prefix, Settings.int("db_backup.keep"), reporter) if copy.success
        end
      end

      private def self.prune_remote(client : Storage, prefix : String, keep : Int32, reporter : Jobs::Reporter) : Nil
        keys = client.list(Naming.db_prefix(prefix)).select(&.ends_with?(".db.zst.age")).sort
        return if keys.size <= keep
        keys.first(keys.size - keep).each do |key|
          client.delete(key)
          Hotdish.db.transaction do |conn|
            suffix = Naming.db_prefix("") + File.basename(key)
            conn.query_all("SELECT id, object_prefix FROM backups WHERE kind = 'database' AND status = 'succeeded' AND substr(object_prefix, -length(?)) = ?", suffix, suffix, as: {Int64, String}).each do |id, original|
              next unless client.target.key(original) == client.target.key(key)
              changed = conn.exec("UPDATE backup_copies SET status = 'pruned' WHERE destination_id = ? AND backup_id = ?", client.target.id, id)
              next if changed.rows_affected == 0 && client.target.id != 0
              conn.exec("UPDATE backups SET status = 'pruned' WHERE id = ? AND NOT EXISTS (SELECT 1 FROM backup_copies WHERE backup_id = ? AND status = 'succeeded')", id, id)
            end
          end
          reporter.log("pruned #{key} from #{client.target.name}")
        end
      rescue ex : S3::Error | Error
        reporter.log("couldn't prune old database backups on #{client.target.name}: #{ex.message}")
      end
    end
  end
end
