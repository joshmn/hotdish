require "json"
require "./reporter"
require "./resume"

module Hotdish
  module Jobs
    Log = ::Log.for("jobs")

    record Job,
      id : Int64,
      host_id : Int64,
      vm_id : Int64?,
      vm_name : String?,
      kind : String,
      status : String,
      phase : String?,
      percent : Float64?,
      bytes_done : Int64?,
      bytes_total : Int64?,
      rate : Int64?,
      eta_seconds : Int64?,
      params : String,
      error : String?,
      log : String,
      actor : String,
      created_at : Int64,
      started_at : Int64?,
      finished_at : Int64? do
      include JSON::Serializable

      COLUMNS = "id, host_id, vm_id, vm_name, kind, status, phase, percent, bytes_done, bytes_total, rate, eta_seconds, params, error, log, actor, created_at, started_at, finished_at"

      def self.from_rs(rs : DB::ResultSet) : Job
        new(rs.read(Int64), rs.read(Int64), rs.read(Int64?), rs.read(String?), rs.read(String), rs.read(String),
          rs.read(String?), rs.read(Float64?), rs.read(Int64?), rs.read(Int64?), rs.read(Int64?), rs.read(Int64?),
          rs.read(String), rs.read(String?), rs.read(String), rs.read(String), rs.read(Int64), rs.read(Int64?), rs.read(Int64?))
      end

      def finished? : Bool
        status.in?("succeeded", "failed", "cancelled")
      end
    end

    class DatabaseReporter < Reporter
      getter job_id : Int64
      property? cancelled : Bool = false

      def initialize(@job_id : Int64)
      end

      def topic : String
        "job:#{job_id}"
      end

      def log(line : String) : Nil
        stamped = "#{Time.local.to_s("%H:%M:%S")} #{line}"
        Hotdish.db.writer.exec("UPDATE jobs SET log = log || ? WHERE id = ?", stamped + "\n", job_id)
        Events.publish(topic, "log", {line: stamped})
      end

      def progress(progress : Progress) : Nil
        Hotdish.db.writer.exec(<<-SQL, progress.phase, progress.percent, progress.bytes_done, progress.bytes_total, progress.rate, progress.eta_seconds, job_id)
          UPDATE jobs SET phase = ?, percent = ?, bytes_done = ?, bytes_total = ?, rate = ?, eta_seconds = ? WHERE id = ?
          SQL
        Events.publish(topic, "progress", progress)
      end
    end

    @@reporters = {} of Int64 => DatabaseReporter
    @@vm_locks = {} of String => Mutex
    @@running = Atomic(Int32).new(0)
    @@mutex = Mutex.new

    def self.vm_lock(host_id : Int64, vm_name : String) : Mutex
      @@mutex.synchronize { @@vm_locks["#{host_id}/#{vm_name}"] ||= Mutex.new(:reentrant) }
    end

    def self.with_vm_lock(host_id : Int64, vm_name : String, &)
      vm_lock(host_id, vm_name).synchronize { yield }
    end

    def self.enqueue(kind : String, *, host_id : Int64, actor : String, vm_id : Int64? = nil, vm_name : String? = nil, params = {} of String => String, command_id : String? = nil, &block : DatabaseReporter -> Nil) : Int64
      id = Hotdish.db.writer.exec(<<-SQL, host_id, vm_id, vm_name, kind, params.to_json, command_id, actor).last_insert_id
        INSERT INTO jobs (host_id, vm_id, vm_name, kind, params, command_id, actor) VALUES (?, ?, ?, ?, ?, ?, ?)
        SQL
      reporter = DatabaseReporter.new(id)
      @@mutex.synchronize { @@reporters[id] = reporter }
      @@running.add(1)
      spawn(name: "job-#{id}") { execute(reporter, host_id, vm_name, &block) }
      id
    end

    def self.resume(job : Job, handler : Resume::Handler, &block : DatabaseReporter -> Nil) : Nil
      reporter = DatabaseReporter.new(job.id)
      Resume.hold(job.id)
      @@mutex.synchronize { @@reporters[job.id] = reporter }
      @@running.add(1)
      begin
        handler.claim.try(&.call(job))
      rescue error
        Resume.release(job.id)
        @@mutex.synchronize { @@reporters.delete(job.id) }
        @@running.sub(1)
        raise error
      end
      spawn(name: "job-#{job.id}") do
        begin
          execute(reporter, job.host_id, job.vm_name, resumed: true, &block)
        ensure
          Resume.release(job.id)
          begin
            handler.release.try(&.call(job))
          rescue error
            Log.error(exception: error) { "couldn't release job #{job.id}" }
          end
        end
      end
    end

    def self.remember_call(job_id : Int64, call_id : String, method : String) : Nil
      Hotdish.db.writer.exec("UPDATE jobs SET remote_call_id = ?, remote_method = ? WHERE id = ?", call_id, method, job_id)
    end

    def self.remote_call(job_id : Int64) : {String, String}?
      Hotdish.db.reader.query_one?("SELECT remote_call_id, remote_method FROM jobs WHERE id = ?", job_id) do |rs|
        call_id = rs.read(String?)
        method = rs.read(String?)
        call_id && method ? {call_id, method} : nil
      end
    end

    def self.cancel(id : Int64) : Bool
      reporter = @@mutex.synchronize { @@reporters[id]? }
      return false unless reporter
      reporter.cancelled = true
      reporter.log("cancel requested")
      true
    end

    def self.find(id : Int64) : Job?
      Hotdish.db.reader.query_one?("SELECT #{Job::COLUMNS} FROM jobs WHERE id = ?", id) { |rs| Job.from_rs(rs) }
    end

    def self.recent(limit : Int32 = 50, vm_id : Int64? = nil) : Array(Job)
      if vm_id
        Hotdish.db.reader.query_all("SELECT #{Job::COLUMNS} FROM jobs WHERE vm_id = ? ORDER BY id DESC LIMIT ?", vm_id, limit) { |rs| Job.from_rs(rs) }
      else
        Hotdish.db.reader.query_all("SELECT #{Job::COLUMNS} FROM jobs ORDER BY id DESC LIMIT ?", limit) { |rs| Job.from_rs(rs) }
      end
    end

    def self.running_count : Int32
      @@running.get
    end

    def self.wait_for_idle(timeout : Time::Span) : Bool
      deadline = Time.instant + timeout
      while running_count > 0
        return false if Time.instant > deadline
        sleep 200.milliseconds
      end
      true
    end

    def self.orphaned : Array(Job)
      Hotdish.db.reader.query_all("SELECT #{Job::COLUMNS} FROM jobs WHERE status IN ('queued', 'running') ORDER BY id") { |rs| Job.from_rs(rs) }
    end

    def self.finish(id : Int64, status : String, error : String? = nil) : Nil
      Hotdish.db.writer.exec("UPDATE jobs SET status = ?, error = ?, finished_at = unixepoch() WHERE id = ?", status, error, id)
      Events.publish("job:#{id}", "status", {status: status, error: error})
    end

    private def self.execute(reporter : DatabaseReporter, host_id : Int64, vm_name : String?, resumed : Bool = false, & : DatabaseReporter -> Nil) : Nil
      id = reporter.job_id
      unless resumed
        Hotdish.db.writer.exec("UPDATE jobs SET status = 'running', started_at = unixepoch() WHERE id = ?", id)
        Events.publish(reporter.topic, "status", {status: "running", error: nil})
      end
      if vm_name
        with_vm_lock(host_id, vm_name) { yield reporter }
      else
        yield reporter
      end
      finish(id, "succeeded")
    rescue Settled
    rescue Cancelled
      reporter.log("cancelled")
      finish(reporter.job_id, "cancelled")
    rescue error
      Log.error(exception: error) { "job #{reporter.job_id} failed" }
      reporter.log("failed: #{error.message}")
      finish(reporter.job_id, "failed", error.message)
    ensure
      @@running.sub(1)
      @@mutex.synchronize { @@reporters.delete(reporter.job_id) }
    end
  end
end
