module Hotdish
  module VMs
    module Moving
      ACTIVE = "state IN ('running', 'switched')"

      record Row,
        id : Int64,
        vm_id : Int64,
        vm_name : String,
        job_id : Int64?,
        source_host_id : Int64,
        target_host_id : Int64,
        address_id : Int64?,
        state : String,
        was_running : Bool,
        started_on_target : Bool,
        error : String?,
        created_at : Int64 do
        COLUMNS = "id, vm_id, vm_name, job_id, source_host_id, target_host_id, address_id, state, was_running, started_on_target, error, created_at"

        def self.from_rs(rs : DB::ResultSet) : Row
          new(rs.read(Int64), rs.read(Int64), rs.read(String), rs.read(Int64?), rs.read(Int64), rs.read(Int64), rs.read(Int64?),
            rs.read(String), rs.read(Int64) == 1, rs.read(Int64) == 1, rs.read(String?), rs.read(Int64))
        end

        def switched? : Bool
          state == "switched"
        end
      end

      def self.active?(vm_id : Int64) : Bool
        !Hotdish.db.reader.query_one?("SELECT 1 FROM vm_moves WHERE vm_id = ? AND #{ACTIVE} LIMIT 1", vm_id, as: Int64).nil?
      end

      def self.active_ids : Set(Int64)
        Hotdish.db.reader.query_all("SELECT vm_id FROM vm_moves WHERE #{ACTIVE}", as: Int64).to_set
      end

      def self.active(vm_id : Int64) : Row?
        Hotdish.db.reader.query_one?("SELECT #{Row::COLUMNS} FROM vm_moves WHERE vm_id = ? AND #{ACTIVE} ORDER BY id DESC LIMIT 1", vm_id) { |rs| Row.from_rs(rs) }
      end

      def self.for_job(job_id : Int64) : Row?
        Hotdish.db.reader.query_one?("SELECT #{Row::COLUMNS} FROM vm_moves WHERE job_id = ? ORDER BY id DESC LIMIT 1", job_id) { |rs| Row.from_rs(rs) }
      end

      def self.leftovers : Array(Row)
        Hotdish.db.reader.query_all(<<-SQL) { |rs| Row.from_rs(rs) }
          SELECT #{Row::COLUMNS} FROM vm_moves
          WHERE #{ACTIVE} AND job_id IN (SELECT id FROM jobs WHERE status IN ('succeeded', 'failed', 'cancelled'))
          ORDER BY id
          SQL
      end

      def self.find?(id : Int64) : Row?
        Hotdish.db.reader.query_one?("SELECT #{Row::COLUMNS} FROM vm_moves WHERE id = ?", id) { |rs| Row.from_rs(rs) }
      end

      def self.arriving?(host_id : Int64, name : String) : Bool
        !Hotdish.db.reader.query_one?("SELECT 1 FROM vm_moves WHERE target_host_id = ? AND vm_name = ? AND #{ACTIVE} LIMIT 1", host_id, name, as: Int64).nil?
      end

      def self.leaving?(host_id : Int64, name : String) : Bool
        !Hotdish.db.reader.query_one?("SELECT 1 FROM vm_moves WHERE source_host_id = ? AND vm_name = ? AND #{ACTIVE} LIMIT 1", host_id, name, as: Int64).nil?
      end

      def self.target_name(vm_id : Int64) : String?
        Hotdish.db.reader.query_one?(
          "SELECT h.name FROM vm_moves m JOIN hosts h ON h.id = m.target_host_id WHERE m.vm_id = ? AND m.#{ACTIVE} ORDER BY m.id DESC LIMIT 1", vm_id, as: String
        )
      end

      def self.attach_job(id : Int64, job_id : Int64) : Nil
        Hotdish.db.writer.exec("UPDATE vm_moves SET job_id = ? WHERE id = ?", job_id, id)
      end

      def self.mark_was_running(id : Int64, running : Bool) : Nil
        Hotdish.db.writer.exec("UPDATE vm_moves SET was_running = ? WHERE id = ?", running ? 1 : 0, id)
      end

      def self.mark_started(id : Int64) : Nil
        Hotdish.db.writer.exec("UPDATE vm_moves SET started_on_target = 1 WHERE id = ?", id)
      end

      def self.finish(id : Int64, state : String, error : String? = nil) : Nil
        Hotdish.db.writer.exec("UPDATE vm_moves SET state = ?, error = ?, finished_at = unixepoch() WHERE id = ?", state, error, id)
      end
    end
  end
end
