module Hotdish
  module Backups
    class BackupRepository
      def backup(id : Int64) : Backup?
        Hotdish.db.reader.query_one?("SELECT #{Backup::COLUMNS} FROM backups WHERE id = ?", id) { |rs| Backup.from_rs(rs) }
      end

      def backups_for(vm_id : Int64, limit : Int32 = 100, include_pruned : Bool = false) : Array(Backup)
        filter = include_pruned ? "" : "AND status != 'pruned'"
        Hotdish.db.reader.query_all("SELECT #{Backup::COLUMNS} FROM backups WHERE vm_id = ? AND kind != 'database' #{filter} ORDER BY started_at DESC, id DESC LIMIT ?", vm_id, limit) { |rs| Backup.from_rs(rs) }
      end

      def database_backups(limit : Int32 = 20) : Array(Backup)
        Hotdish.db.reader.query_all("SELECT #{Backup::COLUMNS} FROM backups WHERE kind = 'database' ORDER BY started_at DESC, id DESC LIMIT ?", limit) { |rs| Backup.from_rs(rs) }
      end

      def succeeded(vm_id : Int64) : Array(Backup)
        Hotdish.db.reader.query_all("SELECT #{Backup::COLUMNS} FROM backups WHERE vm_id = ? AND status = 'succeeded' AND kind != 'database' ORDER BY started_at DESC, id DESC", vm_id) { |rs| Backup.from_rs(rs) }
      end

      def latest_success(vm_id : Int64) : Backup?
        Hotdish.db.reader.query_one?("SELECT #{Backup::COLUMNS} FROM backups WHERE vm_id = ? AND status = 'succeeded' AND kind != 'database' ORDER BY started_at DESC, id DESC LIMIT 1", vm_id) { |rs| Backup.from_rs(rs) }
      end

      def latest(vm_id : Int64) : Backup?
        Hotdish.db.reader.query_one?("SELECT #{Backup::COLUMNS} FROM backups WHERE vm_id = ? AND kind != 'database' AND status != 'pruned' ORDER BY started_at DESC, id DESC LIMIT 1", vm_id) { |rs| Backup.from_rs(rs) }
      end

      def first_success_at(vm_id : Int64) : Int64?
        Hotdish.db.reader.query_one?("SELECT MIN(started_at) FROM backups WHERE vm_id = ? AND status IN ('succeeded', 'pruned') AND kind != 'database'", vm_id, as: Int64?)
      end

      def database_runs_since(since : Int64) : Array(Due::Run)
        Hotdish.db.reader.query_all("SELECT started_at, finished_at, status FROM backups WHERE kind = 'database' AND started_at >= ?", since) do |rs|
          Due::Run.new(rs.read(Int64), rs.read(Int64?), normalize(rs.read(String)))
        end
      end

      def running_backup?(vm_id : Int64) : Bool
        Hotdish.db.reader.query_one("SELECT COUNT(*) FROM backups WHERE vm_id = ? AND status = 'running'", vm_id, as: Int64) > 0
      end

      def runs_since(vm_id : Int64, since : Int64) : Array(Due::Run)
        Hotdish.db.reader.query_all("SELECT started_at, finished_at, status FROM backups WHERE vm_id = ? AND kind != 'database' AND started_at >= ?", vm_id, since) do |rs|
          started = rs.read(Int64)
          finished = rs.read(Int64?)
          Due::Run.new(started, finished, normalize(rs.read(String)))
        end
      end

      def insert_backup(host_id : Int64, vm_id : Int64?, vm_name : String, kind : String, object_prefix : String, targets : Array(HostTypes::BackupTarget) = [] of HostTypes::BackupTarget) : Int64
        Hotdish.db.transaction do |conn|
          id = conn.exec("INSERT INTO backups (host_id, vm_id, vm_name, kind, object_prefix, status) VALUES (?, ?, ?, ?, ?, 'running')", host_id, vm_id, vm_name, kind, object_prefix).last_insert_id
          Copies.plan(conn, id, targets)
          id
        end
      end

      def begin_backup(host_id : Int64, vm_id : Int64, vm_name : String, kind : String, base_prefix : String, now : Time, targets : Array(HostTypes::BackupTarget) = [] of HostTypes::BackupTarget) : {Int64, String}?
        Hotdish.db.transaction do |conn|
          running = conn.query_one("SELECT COUNT(*) FROM backups WHERE vm_id = ? AND status = 'running'", vm_id, as: Int64)
          next nil if running > 0
          moving = conn.query_one("SELECT COUNT(*) FROM vm_moves WHERE vm_id = ? AND state IN ('running', 'switched')", vm_id, as: Int64)
          next nil if moving > 0
          placeholder = "pending-#{Random::Secure.hex(8)}"
          id = conn.exec("INSERT INTO backups (host_id, vm_id, vm_name, kind, object_prefix, status) VALUES (?, ?, ?, ?, ?, 'running')", host_id, vm_id, vm_name, kind, placeholder).last_insert_id
          prefix = Naming.object_prefix(base_prefix, vm_name, now, id)
          conn.exec("UPDATE backups SET object_prefix = ? WHERE id = ?", prefix, id)
          Copies.plan(conn, id, targets)
          {id, prefix}.as({Int64, String}?)
        end
      end

      def attach_job(backup_id : Int64, job_id : Int64) : Nil
        Hotdish.db.writer.exec("UPDATE backups SET job_id = ? WHERE id = ?", job_id, backup_id)
      end

      def succeed_backup(id : Int64, result : HostTypes::BackupResult) : Bool
        Hotdish.db.transaction do |conn|
          Copies.validate(conn, id, result.copies)
          changed = conn.exec("UPDATE backups SET status = 'succeeded', size_bytes = ?, sha256 = ?, duration_ms = ?, manifest = ?, error = NULL, finished_at = unixepoch() WHERE id = ?", result.size_bytes, result.sha256, result.duration_ms, result.manifest, id).rows_affected == 1
          Copies.record(conn, id, result.copies) if changed
          changed
        end
        ChainLink.new.link(id)
      end

      def fail_backup(id : Int64, status : String, error : String?) : Nil
        Hotdish.db.transaction do |conn|
          conn.exec("UPDATE backups SET status = ?, error = ?, finished_at = unixepoch(), duration_ms = (unixepoch() - started_at) * 1000 WHERE id = ? AND status = 'running'", status, error, id)
          conn.exec("UPDATE backup_copies SET status = 'failed' WHERE backup_id = ? AND status = 'running'", id)
        end
      end

      def mark_pruned(id : Int64) : Nil
        Hotdish.db.writer.exec("UPDATE backups SET status = 'pruned' WHERE id = ?", id)
      end

      def mark_pruned_by_prefix(prefix : String) : Nil
        Hotdish.db.writer.exec("UPDATE backups SET status = 'pruned' WHERE object_prefix = ? AND status = 'succeeded'", prefix)
      end

      def backup_for_job(job_id : Int64) : Backup?
        Hotdish.db.reader.query_one?("SELECT #{Backup::COLUMNS} FROM backups WHERE job_id = ? ORDER BY id LIMIT 1", job_id) { |rs| Backup.from_rs(rs) }
      end

      def backup_for_prefix(prefix : String) : Backup?
        Hotdish.db.reader.query_one?("SELECT #{Backup::COLUMNS} FROM backups WHERE object_prefix = ? AND kind != 'database' LIMIT 1", prefix) { |rs| Backup.from_rs(rs) }
      end

      def apply_late_result(id : Int64, result : HostTypes::BackupResult) : Bool
        applied = Hotdish.db.transaction do |conn|
          Copies.validate(conn, id, result.copies)
          changed = conn.exec("UPDATE backups SET status = 'succeeded', size_bytes = ?, sha256 = ?, duration_ms = ?, manifest = ?, error = NULL, finished_at = COALESCE(finished_at, unixepoch()) WHERE id = ? AND status IN ('running', 'failed', 'cancelled')", result.size_bytes, result.sha256, result.duration_ms, result.manifest, id).rows_affected == 1
          Copies.record(conn, id, result.copies) if changed
          changed
        end
        applied && ChainLink.new.link(id)
      end

      def insert_agent_backup(host_id : Int64, vm_id : Int64, vm_name : String, job_id : Int64, status : String, prefix : String, result : HostTypes::BackupResult?, error : String?, started_at : Int64, finished_at : Int64) : Int64?
        Hotdish.db.transaction do |conn|
          next nil if conn.query_one("SELECT COUNT(*) FROM backups WHERE job_id = ?", job_id, as: Int64) > 0
          next nil if !prefix.empty? && conn.query_one("SELECT COUNT(*) FROM backups WHERE object_prefix = ? AND kind != 'database'", prefix, as: Int64) > 0
          id = conn.exec(<<-SQL, host_id, vm_id, vm_name, prefix, status, result.try(&.size_bytes), result.try(&.sha256), result.try(&.duration_ms) || (finished_at - started_at) * 1000, result.try(&.manifest), error, job_id, started_at, finished_at).last_insert_id
            INSERT INTO backups (host_id, vm_id, vm_name, kind, object_prefix, status, size_bytes, sha256, duration_ms, manifest, error, job_id, started_at, finished_at)
            VALUES (?, ?, ?, 'scheduled', ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            SQL
          Copies.record(conn, id, result.copies) if result
          id.as(Int64?)
        end
      end

      def running_backups : Array(Backup)
        Hotdish.db.reader.query_all("SELECT #{Backup::COLUMNS} FROM backups WHERE status = 'running' ORDER BY id") { |rs| Backup.from_rs(rs) }
      end

      def recover_backup(id : Int64, result : HostTypes::BackupResult) : Bool
        Hotdish.db.transaction do |conn|
          Copies.validate(conn, id, result.copies)
          changed = conn.exec("UPDATE backups SET status = 'succeeded', size_bytes = ?, sha256 = ?, duration_ms = ?, manifest = ?, error = NULL, finished_at = unixepoch() WHERE id = ? AND status = 'running'", result.size_bytes, result.sha256, result.duration_ms, result.manifest, id).rows_affected == 1
          Copies.record(conn, id, result.copies) if changed
          changed
        end
        ChainLink.new.link(id)
      end

      def waiting_backup?(vm_id : Int64) : Bool
        Hotdish.db.reader.query_one(<<-SQL, vm_id, as: Int64) > 0
          SELECT COUNT(*) FROM backups b JOIN jobs j ON j.id = b.job_id
          WHERE b.vm_id = ? AND b.status = 'running' AND j.status = 'waiting'
          SQL
      end

      def stored_bytes(vm_id : Int64) : Int64
        Hotdish.db.reader.query_one("SELECT COALESCE(SUM(#{Backup::TOTAL_BYTES_SQL}), 0) FROM backups WHERE vm_id = ? AND status = 'succeeded' AND kind != 'database'", vm_id, as: Int64)
      end

      def total_stored_bytes : Int64
        Hotdish.db.reader.query_one("SELECT COALESCE(SUM(#{Backup::TOTAL_BYTES_SQL}), 0) FROM backups WHERE status = 'succeeded'", as: Int64)
      end

      private def normalize(status : String) : String
        status == "pruned" ? "succeeded" : status
      end
    end
  end
end
