module Hotdish
  module Backups
    class DrillRepository
      def reservations(host_id : Int64) : Array({Int64, Int64?, String?})
        Hotdish.db.reader.query_all(<<-SQL, host_id, as: {Int64, Int64?, String?})
          SELECT d.vm_id, d.backup_id, CASE WHEN json_valid(j.params) THEN json_extract(j.params, '$.drill_vm') END
          FROM drills d JOIN vms v ON v.id = d.vm_id LEFT JOIN jobs j ON j.id = d.job_id
          WHERE d.status = 'running' AND v.host_id = ?
          SQL
      end

      def running_drills? : Bool
        Hotdish.db.reader.query_one("SELECT COUNT(*) FROM drills WHERE status = 'running'", as: Int64) > 0
      end

      def drill(id : Int64) : Drill?
        Hotdish.db.reader.query_one?("SELECT #{Drill::COLUMNS} FROM drills WHERE id = ?", id) { |rs| Drill.from_rs(rs) }
      end

      def drill_for_job(job_id : Int64) : Drill?
        Hotdish.db.reader.query_one?("SELECT #{Drill::COLUMNS} FROM drills WHERE job_id = ? LIMIT 1", job_id) { |rs| Drill.from_rs(rs) }
      end

      def insert_agent_drill(vm_id : Int64, backup_id : Int64?, job_id : Int64, status : String, error : String?, started_at : Int64, finished_at : Int64) : Int64?
        Hotdish.db.transaction do |conn|
          next nil if conn.query_one("SELECT COUNT(*) FROM drills WHERE job_id = ?", job_id, as: Int64) > 0
          conn.exec("INSERT INTO drills (vm_id, backup_id, status, error, duration_ms, job_id, started_at, finished_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)", vm_id, backup_id, status, error, (finished_at - started_at) * 1000, job_id, started_at, finished_at).last_insert_id.as(Int64?)
        end
      end

      def interrupted_drills : Nil
        Hotdish.db.writer.exec(<<-SQL)
          UPDATE drills SET status = 'failed', error = 'the panel restarted while this drill was running', finished_at = unixepoch()
          WHERE status = 'running' AND (job_id IS NULL OR job_id NOT IN (SELECT id FROM jobs WHERE status = 'waiting'))
          SQL
      end

      def insert_drill(vm_id : Int64, backup_id : Int64?, status : String = "running", error : String? = nil) : Int64
        finished = status == "running" ? nil : Time.utc.to_unix
        Hotdish.db.writer.exec("INSERT INTO drills (vm_id, backup_id, status, error, finished_at) VALUES (?, ?, ?, ?, ?)", vm_id, backup_id, status, error, finished).last_insert_id
      end

      def attach_drill_job(id : Int64, job_id : Int64) : Nil
        Hotdish.db.writer.exec("UPDATE drills SET job_id = ? WHERE id = ?", job_id, id)
      end

      def finish_drill(id : Int64, status : String, error : String?) : Nil
        Hotdish.db.writer.exec("UPDATE drills SET status = ?, error = ?, finished_at = unixepoch(), duration_ms = (unixepoch() - started_at) * 1000 WHERE id = ?", status, error, id)
      end

      def drills(vm_id : Int64, limit : Int32 = 20) : Array(Drill)
        Hotdish.db.reader.query_all("SELECT #{Drill::COLUMNS} FROM drills WHERE vm_id = ? ORDER BY started_at DESC, id DESC LIMIT ?", vm_id, limit) { |rs| Drill.from_rs(rs) }
      end

      def last_drill(vm_id : Int64, statuses : Array(String)? = nil) : Drill?
        if statuses
          marks = statuses.map { "?" }.join(", ")
          args = [vm_id.as(DB::Any)] + statuses.map(&.as(DB::Any))
          Hotdish.db.reader.query_one?("SELECT #{Drill::COLUMNS} FROM drills WHERE vm_id = ? AND status IN (#{marks}) ORDER BY started_at DESC, id DESC LIMIT 1", args: args) { |rs| Drill.from_rs(rs) }
        else
          Hotdish.db.reader.query_one?("SELECT #{Drill::COLUMNS} FROM drills WHERE vm_id = ? ORDER BY started_at DESC, id DESC LIMIT 1", vm_id) { |rs| Drill.from_rs(rs) }
        end
      end

      def running_drill?(vm_id : Int64) : Bool
        Hotdish.db.reader.query_one("SELECT COUNT(*) FROM drills WHERE vm_id = ? AND status = 'running'", vm_id, as: Int64) > 0
      end
    end
  end
end
