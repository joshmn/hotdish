require "json"
require "./due"

module Hotdish
  module Snapshots
    module Store
      KEEP_RUNS_DAYS = 30

      record LastRun, slot_at : Int64, started_at : Int64, finished_at : Int64?, status : String, snapshot : String?, reason : String?, job_id : Int64? do
        include JSON::Serializable
      end

      record ActiveJob, id : Int64, kind : String

      def self.autos(vm_id : Int64) : Set(String)
        Hotdish.db.reader.query_all("SELECT snapshot FROM snapshot_autos WHERE vm_id = ?", vm_id, as: String).to_set
      end

      def self.mark_auto(vm_id : Int64, snapshot : String) : Nil
        Hotdish.db.writer.exec("INSERT OR IGNORE INTO snapshot_autos (vm_id, snapshot) VALUES (?, ?)", vm_id, snapshot)
      end

      def self.forget_missing(vm_id : Int64, present : Array(String)) : Nil
        (autos(vm_id) - present.to_set).each do |name|
          Hotdish.db.writer.exec("DELETE FROM snapshot_autos WHERE vm_id = ? AND snapshot = ?", vm_id, name)
        end
      end

      def self.runs(vm_id : Int64, since : Int64) : Array(Due::Run)
        Hotdish.db.reader.query_all("SELECT slot_at, started_at, status, final FROM snapshot_runs WHERE vm_id = ? AND slot_at >= ? ORDER BY id", vm_id, since) do |rs|
          Due::Run.new(rs.read(Int64), rs.read(Int64), rs.read(String), rs.read(Int64) == 1)
        end
      end

      def self.start_run(vm_id : Int64, slot_at : Int64, now : Int64) : Int64
        Hotdish.db.writer.exec("INSERT INTO snapshot_runs (vm_id, slot_at, started_at, status) VALUES (?, ?, ?, 'running')", vm_id, slot_at, now).last_insert_id
      end

      def self.finish_run(id : Int64, status : String, snapshot : String?, reason : String?, job_id : Int64?) : Nil
        Hotdish.db.writer.exec("UPDATE snapshot_runs SET status = ?, snapshot = ?, reason = ?, job_id = ?, finished_at = unixepoch() WHERE id = ?", status, snapshot, reason, job_id, id)
      end

      def self.skip(vm_id : Int64, slot_at : Int64, reason : String, final : Bool, now : Int64) : Bool
        Hotdish.db.transaction do |conn|
          last = conn.query_one?("SELECT id, status, reason FROM snapshot_runs WHERE vm_id = ? AND slot_at = ? ORDER BY id DESC LIMIT 1", vm_id, slot_at, as: {Int64, String, String?})
          if last && last[1] == "skipped" && last[2] == reason
            conn.exec("UPDATE snapshot_runs SET started_at = ?, finished_at = ?, final = ? WHERE id = ?", now, now, final ? 1 : 0, last[0])
            false
          else
            conn.exec("INSERT INTO snapshot_runs (vm_id, slot_at, started_at, finished_at, status, final, reason) VALUES (?, ?, ?, ?, 'skipped', ?, ?)", vm_id, slot_at, now, now, final ? 1 : 0, reason)
            true
          end
        end
      end

      def self.last_run(vm_id : Int64) : LastRun?
        Hotdish.db.reader.query_one?("SELECT slot_at, started_at, finished_at, status, snapshot, reason, job_id FROM snapshot_runs WHERE vm_id = ? ORDER BY id DESC LIMIT 1", vm_id) do |rs|
          LastRun.new(rs.read(Int64), rs.read(Int64), rs.read(Int64?), rs.read(String), rs.read(String?), rs.read(String?), rs.read(Int64?))
        end
      end

      def self.interrupted! : Nil
        Hotdish.db.writer.exec("UPDATE snapshot_runs SET status = 'failed', reason = 'the panel restarted while it was running', finished_at = unixepoch() WHERE status = 'running'")
      end

      def self.prune_runs(now : Int64) : Nil
        Hotdish.db.writer.exec("DELETE FROM snapshot_runs WHERE started_at < ?", now - KEEP_RUNS_DAYS.to_i64 * 86_400)
      end

      def self.running_backup?(vm_id : Int64) : Bool
        Hotdish.db.reader.query_one("SELECT COUNT(*) FROM backups WHERE vm_id = ? AND status = 'running'", vm_id, as: Int64) > 0
      end

      def self.active_job(vm_id : Int64) : ActiveJob?
        Hotdish.db.reader.query_one?("SELECT id, kind FROM jobs WHERE vm_id = ? AND status IN ('queued', 'waiting', 'running') ORDER BY id DESC LIMIT 1", vm_id) do |rs|
          ActiveJob.new(rs.read(Int64), rs.read(String))
        end
      end
    end
  end
end
