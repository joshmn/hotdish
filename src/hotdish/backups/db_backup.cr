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
        if S3.target?.nil?
          if snapshot = local_snapshot_after(slot.to_unix)
            runs << Due::Run.new(snapshot, nil, "succeeded")
          end
        end
        Due.slot_due?(slot, now, runs)
      end

      def self.enqueue(actor : Audit::Actor = Audit::Actor.system) : Int64?
        target = S3.target?
        now = Time.utc
        host_id = Hotdish.db.reader.query_one?("SELECT id FROM hosts ORDER BY id LIMIT 1", as: Int64)
        unless host_id
          spawn(name: "db-backup") { run_unattended(actor, now) }
          return nil
        end
        row_id = target ? Store.insert_backup(host_id, nil, "_hotdish", "database", Naming.db_key(target.prefix, now)) : nil
        subject = row_id.try { |id| Store.backup(id) }.try { |row| Jobs::Subject.backup(row.id, row.vm_name, row.started_at) }
        Jobs.enqueue("db_backup", host_id: host_id, actor: actor, params: {"s3" => (!target.nil?).to_s}, subject: subject) do |reporter|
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
          target = S3.target?
          unless target
            reporter.log("s3 isn't configured, so only the local snapshot was kept")
            return
          end
          upload(row_id, target, local, now, started, reporter)
          Audit.record("backup.database", actor, target: "controller", details: {"file" => File.basename(local)})
          Monitoring::Alerts.resolve("backup_failed", "controller:db")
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

      private def self.upload(row_id : Int64?, target : HostTypes::S3Target, local : String, now : Time, started : Time::Instant, reporter : Jobs::Reporter) : Nil
        client = S3::Client.new(target)
        key = Naming.db_key(target.prefix, now)
        reporter.phase("upload")
        uploaded = Transfer.upload_file(client, local, key, Keys.age_recipient, reporter)
        remote = client.head(key)
        raise Error.new("uploaded #{uploaded.upload.bytes} bytes but the bucket lists #{remote.inspect}") unless remote == uploaded.upload.bytes
        if row_id
          result = HostTypes::BackupResult.new(key, uploaded.upload.bytes, uploaded.upload.sha256, (Time.instant - started).total_milliseconds.to_i64, %({"key":"#{key}"}))
          Store.succeed_backup(row_id, result)
        end
        reporter.log("database backup uploaded to #{key}")
        prune_remote(client, target, Settings.int("db_backup.keep"), reporter)
      end

      def self.prune_remote(client : S3::Client, target : HostTypes::S3Target, keep : Int32, reporter : Jobs::Reporter) : Nil
        keys = client.list(Naming.db_prefix(target.prefix)).select(&.ends_with?(".db.zst.age")).sort
        return if keys.size <= keep
        keys.first(keys.size - keep).each do |key|
          client.delete(key)
          Store.mark_pruned_by_prefix(key)
          reporter.log("pruned #{key}")
        end
      rescue ex : S3::Error
        reporter.log("couldn't prune old database backups from the bucket: #{ex.message}")
      end
    end
  end
end
