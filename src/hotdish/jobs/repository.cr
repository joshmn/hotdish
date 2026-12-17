module Hotdish
  module Jobs
    class Repository
      def remember_call(job_id : Int64, call_id : String, method : String) : Nil
        Hotdish.db.writer.exec("UPDATE jobs SET remote_call_id = ?, remote_method = ? WHERE id = ?", call_id, method, job_id)
      end

      def remote_call(job_id : Int64) : {String, String}?
        Hotdish.db.reader.query_one?("SELECT remote_call_id, remote_method FROM jobs WHERE id = ?", job_id) do |rs|
          call_id = rs.read(String?)
          method = rs.read(String?)
          call_id && method ? {call_id, method} : nil
        end
      end

      def find(id : Int64) : Job?
        Hotdish.db.reader.query_one?("SELECT #{Job::COLUMNS} FROM jobs WHERE id = ?", id) { |rs| Job.from_rs(rs) }
      end

      def phases(job_id : Int64) : Array(PhaseMark)
        Hotdish.db.reader.query_all("SELECT phase, at FROM job_phases WHERE job_id = ? ORDER BY rowid", job_id) { |rs| PhaseMark.new(rs.read(String), rs.read(Int64)) }
      end

      def set_subject(job_id : Int64, subject : Subject) : Nil
        Hotdish.db.writer.exec("UPDATE jobs SET subject_type = ?, subject_id = ?, subject_label = ? WHERE id = ?", subject.type, subject.id, subject.label, job_id)
      end

      def for_subject(type : String, id : Int64, limit : Int32 = 20) : Array(Job)
        Hotdish.db.reader.query_all("SELECT #{Job::COLUMNS} FROM jobs WHERE subject_type = ? AND subject_id = ? ORDER BY created_at DESC, id DESC LIMIT ?", type, id, limit) { |rs| Job.from_rs(rs) }
      end

      def for_vm_backups(vm_id : Int64, limit : Int32 = 20) : Array(Job)
        Hotdish.db.reader.query_all("SELECT #{Job::COLUMNS} FROM jobs WHERE subject_type = 'backup' AND subject_id IN (SELECT id FROM backups WHERE vm_id = ?) ORDER BY id DESC LIMIT ?", vm_id, limit) { |rs| Job.from_rs(rs) }
      end

      def for_vm(vm_id : Int64, limit : Int32 = 20) : Array(Job)
        Hotdish.db.reader.query_all("SELECT #{Job::COLUMNS} FROM jobs WHERE vm_id = ? OR (subject_type = 'vm' AND subject_id = ?) ORDER BY id DESC LIMIT ?", vm_id, vm_id, limit) { |rs| Job.from_rs(rs) }
      end

      def list(limit : Int32 = 50, *, vm_name : String? = nil, status : String? = nil, subject_type : String? = nil, subject_id : Int64? = nil, host_id : Int64? = nil, filter : Filter? = nil) : Array(Job)
        clauses = [] of String
        args = [] of DB::Any
        if filter
          sql, values = filter.where
          clauses << sql unless sql.empty?
          args.concat(values)
        end
        {"vm_name" => vm_name, "status" => status, "subject_type" => subject_type}.each do |column, value|
          next unless value
          clauses << "#{column} = ?"
          args << value
        end
        {"subject_id" => subject_id, "host_id" => host_id}.each do |column, value|
          next unless value
          clauses << "#{column} = ?"
          args << value
        end
        args << limit.to_i64
        where = clauses.empty? ? "" : "WHERE #{clauses.join(" AND ")}"
        Hotdish.db.reader.query_all("SELECT #{Job::COLUMNS} FROM jobs #{where} ORDER BY id DESC LIMIT ?", args: args) { |rs| Job.from_rs(rs) }
      end

      def recent(limit : Int32 = 50, vm_id : Int64? = nil) : Array(Job)
        if vm_id
          Hotdish.db.reader.query_all("SELECT #{Job::COLUMNS} FROM jobs WHERE vm_id = ? ORDER BY id DESC LIMIT ?", vm_id, limit) { |rs| Job.from_rs(rs) }
        else
          Hotdish.db.reader.query_all("SELECT #{Job::COLUMNS} FROM jobs ORDER BY id DESC LIMIT ?", limit) { |rs| Job.from_rs(rs) }
        end
      end

      def orphaned : Array(Job)
        Hotdish.db.reader.query_all("SELECT #{Job::COLUMNS} FROM jobs WHERE status IN ('queued', 'running') AND (command_id IS NULL OR command_id NOT LIKE 'agent:%') ORDER BY id") { |rs| Job.from_rs(rs) }
      end

      def finish(id : Int64, status : String, error : String? = nil, at : Int64? = nil) : Nil
        Hotdish.db.writer.exec("UPDATE jobs SET status = ?, error = ?, finished_at = COALESCE(?, unixepoch()) WHERE id = ?", status, error, at, id)
        Events.publish("job:#{id}", "status", {status: status, error: error})
      end
    end
  end
end
