require "json"
require "./backups"
require "./backup"
require "./schedule"
require "./drill"
require "./due"
require "./manifest"
require "./naming"
require "./chain"

module Hotdish
  module Backups
    module Store
      def self.backup(id : Int64) : Backup?
        Hotdish.db.reader.query_one?("SELECT #{Backup::COLUMNS} FROM backups WHERE id = ?", id) { |rs| Backup.from_rs(rs) }
      end

      def self.backups_for(vm_id : Int64, limit : Int32 = 100, include_pruned : Bool = false) : Array(Backup)
        filter = include_pruned ? "" : "AND status != 'pruned'"
        Hotdish.db.reader.query_all("SELECT #{Backup::COLUMNS} FROM backups WHERE vm_id = ? AND kind != 'database' #{filter} ORDER BY started_at DESC, id DESC LIMIT ?", vm_id, limit) { |rs| Backup.from_rs(rs) }
      end

      def self.database_backups(limit : Int32 = 20) : Array(Backup)
        Hotdish.db.reader.query_all("SELECT #{Backup::COLUMNS} FROM backups WHERE kind = 'database' ORDER BY started_at DESC, id DESC LIMIT ?", limit) { |rs| Backup.from_rs(rs) }
      end

      def self.succeeded(vm_id : Int64) : Array(Backup)
        Hotdish.db.reader.query_all("SELECT #{Backup::COLUMNS} FROM backups WHERE vm_id = ? AND status = 'succeeded' AND kind != 'database' ORDER BY started_at DESC, id DESC", vm_id) { |rs| Backup.from_rs(rs) }
      end

      def self.latest_success(vm_id : Int64) : Backup?
        Hotdish.db.reader.query_one?("SELECT #{Backup::COLUMNS} FROM backups WHERE vm_id = ? AND status = 'succeeded' AND kind != 'database' ORDER BY started_at DESC, id DESC LIMIT 1", vm_id) { |rs| Backup.from_rs(rs) }
      end

      def self.latest(vm_id : Int64) : Backup?
        Hotdish.db.reader.query_one?("SELECT #{Backup::COLUMNS} FROM backups WHERE vm_id = ? AND kind != 'database' AND status != 'pruned' ORDER BY started_at DESC, id DESC LIMIT 1", vm_id) { |rs| Backup.from_rs(rs) }
      end

      def self.first_success_at(vm_id : Int64) : Int64?
        Hotdish.db.reader.query_one?("SELECT MIN(started_at) FROM backups WHERE vm_id = ? AND status IN ('succeeded', 'pruned') AND kind != 'database'", vm_id, as: Int64?)
      end

      def self.database_runs_since(since : Int64) : Array(Due::Run)
        Hotdish.db.reader.query_all("SELECT started_at, finished_at, status FROM backups WHERE kind = 'database' AND started_at >= ?", since) do |rs|
          Due::Run.new(rs.read(Int64), rs.read(Int64?), normalize(rs.read(String)))
        end
      end

      def self.running_drills? : Bool
        Hotdish.db.reader.query_one("SELECT COUNT(*) FROM drills WHERE status = 'running'", as: Int64) > 0
      end

      def self.running_backup?(vm_id : Int64) : Bool
        Hotdish.db.reader.query_one("SELECT COUNT(*) FROM backups WHERE vm_id = ? AND status = 'running'", vm_id, as: Int64) > 0
      end

      def self.runs_since(vm_id : Int64, since : Int64) : Array(Due::Run)
        Hotdish.db.reader.query_all("SELECT started_at, finished_at, status FROM backups WHERE vm_id = ? AND kind != 'database' AND started_at >= ?", vm_id, since) do |rs|
          started = rs.read(Int64)
          finished = rs.read(Int64?)
          Due::Run.new(started, finished, normalize(rs.read(String)))
        end
      end

      def self.insert_backup(host_id : Int64, vm_id : Int64?, vm_name : String, kind : String, object_prefix : String) : Int64
        Hotdish.db.writer.exec("INSERT INTO backups (host_id, vm_id, vm_name, kind, object_prefix, status) VALUES (?, ?, ?, ?, ?, 'running')", host_id, vm_id, vm_name, kind, object_prefix).last_insert_id
      end

      def self.begin_backup(host_id : Int64, vm_id : Int64, vm_name : String, kind : String, base_prefix : String, now : Time) : {Int64, String}?
        Hotdish.db.transaction do |conn|
          running = conn.query_one("SELECT COUNT(*) FROM backups WHERE vm_id = ? AND status = 'running'", vm_id, as: Int64)
          next nil if running > 0
          moving = conn.query_one("SELECT COUNT(*) FROM vm_moves WHERE vm_id = ? AND state IN ('running', 'switched')", vm_id, as: Int64)
          next nil if moving > 0
          placeholder = "pending-#{Random::Secure.hex(8)}"
          id = conn.exec("INSERT INTO backups (host_id, vm_id, vm_name, kind, object_prefix, status) VALUES (?, ?, ?, ?, ?, 'running')", host_id, vm_id, vm_name, kind, placeholder).last_insert_id
          prefix = Naming.object_prefix(base_prefix, vm_name, now, id)
          conn.exec("UPDATE backups SET object_prefix = ? WHERE id = ?", prefix, id)
          {id, prefix}.as({Int64, String}?)
        end
      end

      def self.chain_of(backup : Backup, limit : Int32 = 200) : Array(Backup)?
        members = [backup]
        seen = Set{backup.id}
        current = backup
        while current.incremental
          parent_id = current.parent_id || return nil
          return nil if members.size >= limit || seen.includes?(parent_id)
          parent = self.backup(parent_id) || return nil
          return nil unless parent.succeeded? && parent.vm_id == backup.vm_id && parent.kind != "database"
          seen << parent_id
          members.unshift(parent)
          current = parent
        end
        members
      end

      def self.dependents(backup_id : Int64) : Array(Backup)
        Hotdish.db.reader.query_all("SELECT #{Backup::COLUMNS} FROM backups WHERE parent_id = ? AND status IN ('succeeded', 'running') ORDER BY started_at, id", backup_id) { |rs| Backup.from_rs(rs) }
      end

      def self.parents_for(vm_id : Int64) : Hash(Int64, Int64?)
        parents = {} of Int64 => Int64?
        Hotdish.db.reader.query("SELECT id, parent_id FROM backups WHERE vm_id = ? AND kind != 'database' AND status IN ('succeeded', 'running')", vm_id) do |rs|
          rs.each { parents[rs.read(Int64)] = rs.read(Int64?) }
        end
        parents
      end

      def self.running_parent_ids(vm_id : Int64) : Array(Int64)
        Hotdish.db.reader.query_all("SELECT parent_id FROM backups WHERE vm_id = ? AND status = 'running' AND parent_id IS NOT NULL", vm_id, as: Int64)
      end

      def self.reading_ids(vm_id : Int64) : Array(Int64)
        Hotdish.db.reader.query_all(<<-SQL, vm_id, as: Int64)
          SELECT b.id FROM backups b WHERE b.vm_id = ? AND (
            EXISTS (SELECT 1 FROM jobs j WHERE j.kind = 'restore' AND j.status IN ('queued', 'waiting', 'running') AND json_extract(j.params, '$.backup_id') = CAST(b.id AS TEXT))
            OR EXISTS (SELECT 1 FROM drills d WHERE d.backup_id = b.id AND d.status = 'running'))
          SQL
      end

      def self.in_use?(backup_id : Int64) : Bool
        jobs = Hotdish.db.reader.query_one(
          "SELECT COUNT(*) FROM jobs WHERE kind IN ('restore', 'backup_delete') AND status IN ('queued', 'waiting', 'running') AND json_extract(params, '$.backup_id') = ?",
          backup_id.to_s, as: Int64
        )
        drills = Hotdish.db.reader.query_one("SELECT COUNT(*) FROM drills WHERE backup_id = ? AND status = 'running'", backup_id, as: Int64)
        jobs + drills > 0
      end

      def self.deleting?(backup_id : Int64) : Bool
        Hotdish.db.reader.query_one("SELECT COUNT(*) FROM jobs WHERE kind = 'backup_delete' AND status IN ('queued', 'waiting', 'running') AND json_extract(params, '$.backup_id') = ?", backup_id.to_s, as: Int64) > 0
      end

      def self.plan_parent(backup_id : Int64, parent_prefix : String?) : Nil
        parent_id = parent_prefix.try { |prefix| backup_for_prefix(prefix).try(&.id) }
        Hotdish.db.writer.exec("UPDATE backups SET parent_id = ? WHERE id = ? AND status = 'running'", parent_id, backup_id)
      end

      def self.link(id : Int64) : Bool
        row = backup(id) || return false
        return true unless row.succeeded?
        text = row.manifest || return true
        manifest = begin
          Manifest.parse(text)
        rescue Error
          return true
        end
        if manifest.full?
          Hotdish.db.writer.exec("UPDATE backups SET parent_id = NULL, incremental = 0, checkpoint = ? WHERE id = ?", manifest.checkpoint, id)
          return true
        end
        problem = chain_problem(row, manifest)
        unless problem
          parent = backup_for_prefix(manifest.parent.not_nil!).not_nil!
          Hotdish.db.writer.exec("UPDATE backups SET parent_id = ?, incremental = 1, checkpoint = ? WHERE id = ?", parent.id, manifest.checkpoint, id)
          return true
        end
        message = "this is a changes-only backup and #{problem}, so it can't be restored"
        Hotdish.db.writer.exec("UPDATE backups SET status = 'failed', error = ?, incremental = 1, checkpoint = NULL WHERE id = ?", message, id)
        Log.warn { "marked backup #{id} of #{row.vm_name} failed: #{message}" }
        false
      end

      private def self.chain_problem(row : Backup, manifest : Manifest) : String?
        return "its list of earlier backups doesn't add up" unless manifest.chain_ok?(row.object_prefix)
        parent_prefix = manifest.parent.not_nil!
        parent = backup_for_prefix(parent_prefix) || return "the panel has no record of the backup it builds on"
        return "the backup it builds on belongs to another VM" unless parent.vm_id == row.vm_id && parent.host_id == row.host_id
        return "the backup it builds on is #{parent.status}" unless parent.succeeded?
        return "the backup it builds on has no checkpoint" unless parent.checkpoint && parent.checkpoint == manifest.parent_checkpoint
        members = chain_of(parent) || return "an earlier backup in its chain no longer exists"
        return "its list of earlier backups differs from the panel's" unless members.size == manifest.chain.size
        members.zip(manifest.chain).each do |(member, link)|
          return "its list of earlier backups differs from the panel's" unless member.object_prefix == link.object_prefix && member.sha256 == link.sha256 && member.size_bytes == link.size_bytes
          known = begin
            Chain.piece(member).disks
          rescue Error
            return "an earlier backup in its chain has extra disks the panel can't read"
          end
          return "its list of earlier backups differs from the panel's" unless HostTypes::ChainDisk.same?(known, link.disks)
        end
        names = manifest.disks.map(&.name).sort
        return "its extra disks differ from the ones in the backups it builds on" unless manifest.chain.all? { |link| link.disks.map(&.name).sort == names }
        nil
      end

      def self.attach_job(backup_id : Int64, job_id : Int64) : Nil
        Hotdish.db.writer.exec("UPDATE backups SET job_id = ? WHERE id = ?", job_id, backup_id)
      end

      def self.succeed_backup(id : Int64, result : HostTypes::BackupResult) : Bool
        Hotdish.db.writer.exec("UPDATE backups SET status = 'succeeded', size_bytes = ?, sha256 = ?, duration_ms = ?, manifest = ?, error = NULL, finished_at = unixepoch() WHERE id = ?", result.size_bytes, result.sha256, result.duration_ms, result.manifest, id)
        link(id)
      end

      def self.fail_backup(id : Int64, status : String, error : String?) : Nil
        Hotdish.db.writer.exec("UPDATE backups SET status = ?, error = ?, finished_at = unixepoch(), duration_ms = (unixepoch() - started_at) * 1000 WHERE id = ? AND status = 'running'", status, error, id)
      end

      def self.mark_pruned(id : Int64) : Nil
        Hotdish.db.writer.exec("UPDATE backups SET status = 'pruned' WHERE id = ?", id)
      end

      def self.mark_pruned_by_prefix(prefix : String) : Nil
        Hotdish.db.writer.exec("UPDATE backups SET status = 'pruned' WHERE object_prefix = ? AND status = 'succeeded'", prefix)
      end

      def self.backup_for_job(job_id : Int64) : Backup?
        Hotdish.db.reader.query_one?("SELECT #{Backup::COLUMNS} FROM backups WHERE job_id = ? ORDER BY id LIMIT 1", job_id) { |rs| Backup.from_rs(rs) }
      end

      def self.backup_for_prefix(prefix : String) : Backup?
        Hotdish.db.reader.query_one?("SELECT #{Backup::COLUMNS} FROM backups WHERE object_prefix = ? AND kind != 'database' LIMIT 1", prefix) { |rs| Backup.from_rs(rs) }
      end

      def self.apply_late_result(id : Int64, result : HostTypes::BackupResult) : Bool
        applied = Hotdish.db.writer.exec("UPDATE backups SET status = 'succeeded', size_bytes = ?, sha256 = ?, duration_ms = ?, manifest = ?, error = NULL, finished_at = COALESCE(finished_at, unixepoch()) WHERE id = ? AND status IN ('running', 'failed', 'cancelled')", result.size_bytes, result.sha256, result.duration_ms, result.manifest, id).rows_affected == 1
        applied && link(id)
      end

      def self.insert_agent_backup(host_id : Int64, vm_id : Int64, vm_name : String, job_id : Int64, status : String, prefix : String, result : HostTypes::BackupResult?, error : String?, started_at : Int64, finished_at : Int64) : Int64?
        Hotdish.db.transaction do |conn|
          next nil if conn.query_one("SELECT COUNT(*) FROM backups WHERE job_id = ?", job_id, as: Int64) > 0
          next nil if !prefix.empty? && conn.query_one("SELECT COUNT(*) FROM backups WHERE object_prefix = ? AND kind != 'database'", prefix, as: Int64) > 0
          conn.exec(<<-SQL, host_id, vm_id, vm_name, prefix, status, result.try(&.size_bytes), result.try(&.sha256), result.try(&.duration_ms) || (finished_at - started_at) * 1000, result.try(&.manifest), error, job_id, started_at, finished_at).last_insert_id.as(Int64?)
            INSERT INTO backups (host_id, vm_id, vm_name, kind, object_prefix, status, size_bytes, sha256, duration_ms, manifest, error, job_id, started_at, finished_at)
            VALUES (?, ?, ?, 'scheduled', ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            SQL
        end
      end

      def self.drill(id : Int64) : Drill?
        Hotdish.db.reader.query_one?("SELECT #{Drill::COLUMNS} FROM drills WHERE id = ?", id) { |rs| Drill.from_rs(rs) }
      end

      def self.drill_for_job(job_id : Int64) : Drill?
        Hotdish.db.reader.query_one?("SELECT #{Drill::COLUMNS} FROM drills WHERE job_id = ? LIMIT 1", job_id) { |rs| Drill.from_rs(rs) }
      end

      def self.insert_agent_drill(vm_id : Int64, backup_id : Int64?, job_id : Int64, status : String, error : String?, started_at : Int64, finished_at : Int64) : Int64?
        Hotdish.db.transaction do |conn|
          next nil if conn.query_one("SELECT COUNT(*) FROM drills WHERE job_id = ?", job_id, as: Int64) > 0
          conn.exec("INSERT INTO drills (vm_id, backup_id, status, error, duration_ms, job_id, started_at, finished_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)", vm_id, backup_id, status, error, (finished_at - started_at) * 1000, job_id, started_at, finished_at).last_insert_id.as(Int64?)
        end
      end

      def self.running_backups : Array(Backup)
        Hotdish.db.reader.query_all("SELECT #{Backup::COLUMNS} FROM backups WHERE status = 'running' ORDER BY id") { |rs| Backup.from_rs(rs) }
      end

      def self.recover_backup(id : Int64, result : HostTypes::BackupResult) : Bool
        Hotdish.db.writer.exec("UPDATE backups SET status = 'succeeded', size_bytes = ?, sha256 = ?, duration_ms = ?, manifest = ?, error = NULL, finished_at = unixepoch() WHERE id = ? AND status = 'running'", result.size_bytes, result.sha256, result.duration_ms, result.manifest, id)
        link(id)
      end

      def self.interrupted_drills : Nil
        Hotdish.db.writer.exec(<<-SQL)
          UPDATE drills SET status = 'failed', error = 'the panel restarted while this drill was running', finished_at = unixepoch()
          WHERE status = 'running' AND (job_id IS NULL OR job_id NOT IN (SELECT id FROM jobs WHERE status = 'waiting'))
          SQL
      end

      def self.waiting_backup?(vm_id : Int64) : Bool
        Hotdish.db.reader.query_one(<<-SQL, vm_id, as: Int64) > 0
          SELECT COUNT(*) FROM backups b JOIN jobs j ON j.id = b.job_id
          WHERE b.vm_id = ? AND b.status = 'running' AND j.status = 'waiting'
          SQL
      end

      def self.schedule(vm_id : Int64) : Schedule
        stored = Hotdish.db.reader.query_one?("SELECT #{Schedule::COLUMNS} FROM backup_schedules WHERE vm_id = ?", vm_id) { |rs| Schedule.from_rs(rs) }
        stored ? stored.resolved : Schedule.default(vm_id)
      end

      def self.schedule_changed_at(vm_id : Int64) : Int64?
        Hotdish.db.reader.query_one?("SELECT updated_at FROM backup_schedules WHERE vm_id = ?", vm_id, as: Int64)
      end

      def self.save_schedule(schedule : Schedule) : Nil
        Hotdish.db.writer.exec(<<-SQL, schedule.vm_id, schedule.frequency, schedule.hour, schedule.weekday, schedule.keep_daily, schedule.keep_weekly, schedule.drill_interval_days, schedule.full_every_days, schedule.keep_monthly, schedule.max_age_days, schedule.max_size_gb, schedule.custom_timing ? 1 : 0, schedule.custom_retention ? 1 : 0, schedule.custom_size ? 1 : 0, schedule.copy_method)
          INSERT INTO backup_schedules (vm_id, frequency, hour, weekday, keep_daily, keep_weekly, drill_interval_days, full_every_days, keep_monthly, max_age_days, max_size_gb, custom_timing, custom_retention, custom_size, copy_method)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
          ON CONFLICT (vm_id) DO UPDATE SET frequency = excluded.frequency, hour = excluded.hour, weekday = excluded.weekday,
            keep_daily = excluded.keep_daily, keep_weekly = excluded.keep_weekly, drill_interval_days = excluded.drill_interval_days,
            full_every_days = excluded.full_every_days, keep_monthly = excluded.keep_monthly, max_age_days = excluded.max_age_days,
            max_size_gb = excluded.max_size_gb, custom_timing = excluded.custom_timing, custom_retention = excluded.custom_retention,
            custom_size = excluded.custom_size, copy_method = excluded.copy_method, updated_at = unixepoch()
          SQL
      end

      def self.default_timing_changed : Nil
        Hotdish.db.writer.exec("UPDATE backup_schedules SET updated_at = unixepoch() WHERE custom_timing = 0")
      end

      def self.defaults_changed(keys : Enumerable(String)) : Nil
        default_timing_changed if keys.any? { |key| ScheduleDefaults::TIMING.includes?(key) }
      end

      def self.vms_using_defaults : Int64
        Hotdish.db.reader.query_one("SELECT COUNT(*) FROM backup_schedules WHERE custom_timing = 0 OR custom_retention = 0 OR custom_size = 0 OR full_every_days IS NULL", as: Int64)
      end

      def self.stored_bytes(vm_id : Int64) : Int64
        Hotdish.db.reader.query_one("SELECT COALESCE(SUM(#{Backup::TOTAL_BYTES_SQL}), 0) FROM backups WHERE vm_id = ? AND status = 'succeeded' AND kind != 'database'", vm_id, as: Int64)
      end

      def self.total_stored_bytes : Int64
        Hotdish.db.reader.query_one("SELECT COALESCE(SUM(#{Backup::TOTAL_BYTES_SQL}), 0) FROM backups WHERE status = 'succeeded'", as: Int64)
      end

      def self.insert_drill(vm_id : Int64, backup_id : Int64?, status : String = "running", error : String? = nil) : Int64
        finished = status == "running" ? nil : Time.utc.to_unix
        Hotdish.db.writer.exec("INSERT INTO drills (vm_id, backup_id, status, error, finished_at) VALUES (?, ?, ?, ?, ?)", vm_id, backup_id, status, error, finished).last_insert_id
      end

      def self.attach_drill_job(id : Int64, job_id : Int64) : Nil
        Hotdish.db.writer.exec("UPDATE drills SET job_id = ? WHERE id = ?", job_id, id)
      end

      def self.finish_drill(id : Int64, status : String, error : String?) : Nil
        Hotdish.db.writer.exec("UPDATE drills SET status = ?, error = ?, finished_at = unixepoch(), duration_ms = (unixepoch() - started_at) * 1000 WHERE id = ?", status, error, id)
      end

      def self.drills(vm_id : Int64, limit : Int32 = 20) : Array(Drill)
        Hotdish.db.reader.query_all("SELECT #{Drill::COLUMNS} FROM drills WHERE vm_id = ? ORDER BY started_at DESC, id DESC LIMIT ?", vm_id, limit) { |rs| Drill.from_rs(rs) }
      end

      def self.last_drill(vm_id : Int64, statuses : Array(String)? = nil) : Drill?
        if statuses
          marks = statuses.map { "?" }.join(", ")
          args = [vm_id.as(DB::Any)] + statuses.map(&.as(DB::Any))
          Hotdish.db.reader.query_one?("SELECT #{Drill::COLUMNS} FROM drills WHERE vm_id = ? AND status IN (#{marks}) ORDER BY started_at DESC, id DESC LIMIT 1", args: args) { |rs| Drill.from_rs(rs) }
        else
          Hotdish.db.reader.query_one?("SELECT #{Drill::COLUMNS} FROM drills WHERE vm_id = ? ORDER BY started_at DESC, id DESC LIMIT 1", vm_id) { |rs| Drill.from_rs(rs) }
        end
      end

      def self.running_drill?(vm_id : Int64) : Bool
        Hotdish.db.reader.query_one("SELECT COUNT(*) FROM drills WHERE vm_id = ? AND status = 'running'", vm_id, as: Int64) > 0
      end

      def self.alert_threshold(key : String, default : Float64) : Float64
        Hotdish.db.reader.query_one?("SELECT threshold FROM alert_rules WHERE key = ?", key, as: Float64?) || default
      end

      private def self.normalize(status : String) : String
        status == "pruned" ? "succeeded" : status
      end
    end
  end
end
