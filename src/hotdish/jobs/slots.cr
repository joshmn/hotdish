require "./slots/registry"

module Hotdish
  module Jobs
    module Slots
      SETTING = "jobs.heavy_per_host"
      DEFAULT =  2
      MIN     =  1
      MAX     = 10

      LOST = "the panel restarted while this job was waiting for a slot, and it couldn't resume it. Start it again"

      alias Rebuild = Proc(Job, Proc(DatabaseReporter, Nil))

      record Place, position : Int32, host_id : Int64, host_name : String do
        def words : String
          "waiting, #{Slots.ordinal(position)} in line on #{host_name}"
        end
      end

      class_property poll : Time::Span = 1.second

      def self.limit : Int32
        clamp(Settings.string(SETTING).to_i?)
      end

      def self.clamp(value : Int32?) : Int32
        (value || DEFAULT).clamp(MIN, MAX)
      end

      def self.register(kind : String, &rebuild : Job -> Proc(DatabaseReporter, Nil)) : Nil
        Hotdish.application.slots.register(kind, &rebuild)
      end

      def self.unregister(kind : String) : Nil
        Hotdish.application.slots.unregister(kind)
      end

      def self.rebuild?(kind : String) : Rebuild?
        Hotdish.application.slots.rebuild?(kind)
      end

      def self.claim(conn : DB::Connection, job_id : Int64, host_ids : Array(Int64)) : Nil
        host_ids.uniq.each { |host_id| conn.exec("INSERT OR IGNORE INTO job_slots (job_id, host_id) VALUES (?, ?)", job_id, host_id) }
      end

      def self.hosts_for(job_id : Int64) : Array(Int64)
        Hotdish.db.reader.query_all("SELECT host_id FROM job_slots WHERE job_id = ? ORDER BY host_id", job_id, as: Int64)
      end

      def self.admit(job_id : Int64) : Bool
        Hotdish.application.slots.synchronize do
          next false if blocked?(job_id)
          Hotdish.db.writer.exec("UPDATE jobs SET status = 'running', started_at = unixepoch() WHERE id = ? AND status = 'waiting'", job_id).rows_affected > 0
        end
      end

      def self.blocked?(job_id : Int64) : Bool
        cap = limit
        hosts_for(job_id).any? { |host_id| ahead(job_id, host_id) >= cap }
      end

      def self.full?(host_id : Int64) : Bool
        busy = Hotdish.db.reader.query_one(<<-SQL, host_id, as: Int64)
          SELECT COUNT(*) FROM job_slots s JOIN jobs j ON j.id = s.job_id
          WHERE s.host_id = ? AND j.status IN ('running', 'waiting')
          SQL
        busy >= limit
      end

      def self.waiting?(job_id : Int64?) : Bool
        return false unless job_id
        Hotdish.db.reader.query_one?("SELECT status FROM jobs WHERE id = ?", job_id, as: String) == "waiting"
      end

      def self.place(job_id : Int64) : Place?
        places([job_id])[job_id]?
      end

      def self.places(job_ids : Array(Int64)) : Hash(Int64, Place)
        result = {} of Int64 => Place
        return result if job_ids.empty?
        marks = job_ids.map { "?" }.join(", ")
        cap = limit
        blocked = Set(Int64).new
        rows = Hotdish.db.reader.query_all(<<-SQL, args: job_ids.map(&.as(DB::Any))) { |rs| {rs.read(Int64), rs.read(Int64), rs.read(Int64), rs.read(Int64), rs.read(String?)} }
          SELECT s.job_id, s.host_id,
            (SELECT COUNT(*) FROM job_slots o JOIN jobs w ON w.id = o.job_id WHERE o.host_id = s.host_id AND w.status = 'waiting' AND w.id <= s.job_id),
            (SELECT COUNT(*) FROM job_slots o JOIN jobs w ON w.id = o.job_id WHERE o.host_id = s.host_id AND w.status = 'running'),
            (SELECT h.name FROM hosts h WHERE h.id = s.host_id)
          FROM job_slots s JOIN jobs j ON j.id = s.job_id
          WHERE j.status = 'waiting' AND s.job_id IN (#{marks})
          ORDER BY s.job_id, s.host_id
          SQL
        rows.each do |(job_id, host_id, position, running, name)|
          full = running + position - 1 >= cap
          current = result[job_id]?
          if current
            next if blocked.includes?(job_id) && !full
            next if blocked.includes?(job_id) == full && current.position >= position
          end
          blocked << job_id if full
          result[job_id] = Place.new(position.to_i32, host_id, name || "host #{host_id}")
        end
        result
      end

      def self.ordinal(number : Int32) : String
        suffix = if (11..13).includes?(number % 100)
                   "th"
                 else
                   case number % 10
                   when 1 then "st"
                   when 2 then "nd"
                   when 3 then "rd"
                   else        "th"
                   end
                 end
        "#{number}#{suffix}"
      end

      def self.resume_on_boot : Int32
        resumed = 0
        Hotdish.db.reader.query_all("SELECT #{Job::COLUMNS} FROM jobs WHERE status = 'waiting' ORDER BY id") { |rs| Job.from_rs(rs) }.each do |job|
          block = begin
            rebuild?(job.kind).try(&.call(job))
          rescue error
            Log.warn { "couldn't resume waiting job #{job.id}: #{error.message}" }
            nil
          end
          unless block
            DatabaseReporter.new(job.id).log(LOST)
            Jobs.finish(job.id, "failed", LOST)
            next
          end
          Jobs.adopt_waiting(job, &block)
          resumed += 1
        end
        Log.info { "resumed #{resumed} waiting #{resumed == 1 ? "job" : "jobs"}" } if resumed > 0
        resumed
      end

      private def self.ahead(job_id : Int64, host_id : Int64) : Int64
        Hotdish.db.reader.query_one(<<-SQL, host_id, job_id, job_id, as: Int64)
          SELECT COUNT(*) FROM job_slots s JOIN jobs j ON j.id = s.job_id
          WHERE s.host_id = ? AND s.job_id != ? AND (j.status = 'running' OR (j.status = 'waiting' AND j.id < ?))
          SQL
      end
    end
  end
end
