require "json"
require "./reporter"
require "./lines"
require "./resume"
require "./subject"
require "./slots"
require "./filter"
require "../audit"

module Hotdish
  module Jobs
    Log = ::Log.for("jobs")

    class_property idle_poll : Time::Span = 200.milliseconds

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
      legacy_log : String,
      actor : String,
      created_at : Int64,
      started_at : Int64?,
      finished_at : Int64?,
      source_ip : String? = nil,
      token_name : String? = nil,
      subject_type : String? = nil,
      subject_id : Int64? = nil,
      subject_label : String? = nil do
      COLUMNS = "id, host_id, vm_id, vm_name, kind, status, phase, percent, bytes_done, bytes_total, rate, eta_seconds, params, error, log, actor, created_at, started_at, finished_at, source_ip, token_name, subject_type, subject_id, subject_label"

      def self.from_rs(rs : DB::ResultSet) : Job
        new(rs.read(Int64), rs.read(Int64), rs.read(Int64?), rs.read(String?), rs.read(String), rs.read(String),
          rs.read(String?), rs.read(Float64?), rs.read(Int64?), rs.read(Int64?), rs.read(Int64?), rs.read(Int64?),
          rs.read(String), rs.read(String?), rs.read(String), rs.read(String), rs.read(Int64), rs.read(Int64?), rs.read(Int64?),
          rs.read(String?), rs.read(String?), rs.read(String?), rs.read(Int64?), rs.read(String?))
      end

      def log : String
        Lines.text(id, legacy_log, created_at)
      end

      def lines : Array(Line)
        Lines.for(id)
      end

      def subject : Subject
        type = subject_type
        label = subject_label
        return Subject.new(type, subject_id, label || "#{type.tr("_", " ")} #{subject_id}") if type
        if id = vm_id
          return Subject.vm(id, vm_name || "vm #{id}")
        end
        return Subject.vm(nil, vm_name.as(String)) if vm_name
        Subject.new(Subject::HOST, host_id, "host #{host_id}")
      end

      def text_params : Hash(String, String)
        parsed = JSON.parse(params).as_h? || return {} of String => String
        parsed.compact_map { |key, value| value.as_s?.try { |text| {key, text} } }.to_h
      rescue JSON::ParseException
        {} of String => String
      end

      def audit_actor : Audit::Actor
        Audit::Actor.new(actor, source_ip, token_name)
      end

      def to_json(json : JSON::Builder) : Nil
        json.object do
          json.field "id", id
          json.field "host_id", host_id
          json.field "vm_id", vm_id
          json.field "vm_name", vm_name
          json.field "kind", kind
          json.field "status", status
          json.field "phase", phase
          json.field "percent", percent
          json.field "bytes_done", bytes_done
          json.field "bytes_total", bytes_total
          json.field "rate", rate
          json.field "eta_seconds", eta_seconds
          json.field "params", params
          json.field "error", error
          json.field "log", log
          json.field "actor", actor
          json.field "source_ip", source_ip
          json.field "token_name", token_name
          json.field "subject", subject
          json.field "created_at", created_at
          json.field "started_at", started_at
          json.field "finished_at", finished_at
        end
      end

      def finished? : Bool
        status.in?("succeeded", "failed", "cancelled")
      end

      def waiting? : Bool
        status == "waiting"
      end
    end

    class DatabaseReporter < Reporter
      SKEW = 60_i64

      getter job_id : Int64
      property? cancelled : Bool = false
      @day_of : Int64? = nil

      def initialize(@job_id : Int64)
      end

      def topic : String
        "job:#{job_id}"
      end

      def log(line : String) : Nil
        relay(Line.new(line))
      end

      def relay(line : Line) : Nil
        placed = place(line)
        return unless Lines.insert(Hotdish.db.writer, job_id, placed)
        Events.publish(topic, "log", {line: Lines.format(placed, day_of), at_ms: placed.at_ms, source: placed.source})
      end

      def store(line : Line) : Bool
        Lines.insert(Hotdish.db.writer, job_id, place(line))
      end

      private def place(line : Line) : Line
        return line unless line.host_id
        earliest = (day_of - SKEW) * 1000
        latest = Line.now_ms + SKEW * 1000
        line.at_ms.in?(earliest..latest) ? line : line.copy_with(at_ms: line.at_ms.clamp(earliest, latest))
      end

      private def day_of : Int64
        @day_of ||= Hotdish.db.reader.query_one?("SELECT created_at FROM jobs WHERE id = ?", job_id, as: Int64) || Time.utc.to_unix
      end

      def progress(progress : Progress) : Nil
        Hotdish.db.writer.exec(<<-SQL, progress.phase, progress.percent, progress.bytes_done, progress.bytes_total, progress.rate, progress.eta_seconds, job_id)
          UPDATE jobs SET phase = ?, percent = ?, bytes_done = ?, bytes_total = COALESCE(?, bytes_total), rate = ?, eta_seconds = ? WHERE id = ?
          SQL
        Hotdish.db.writer.exec(<<-SQL, job_id, progress.phase, job_id, progress.phase)
          INSERT INTO job_phases (job_id, phase, at)
          SELECT ?, ?, unixepoch()
          WHERE COALESCE((SELECT phase FROM job_phases WHERE job_id = ? ORDER BY rowid DESC LIMIT 1), '') != ?
          SQL
        Events.publish(topic, "progress", progress)
      end
    end

    @@reporters = {} of Int64 => DatabaseReporter
    @@vm_locks = {} of String => Mutex
    @@running = Atomic(Int32).new(0)
    @@waiting = Atomic(Int32).new(0)
    @@mutex = Mutex.new

    def self.vm_lock(host_id : Int64, vm_name : String) : Mutex
      @@mutex.synchronize { @@vm_locks["#{host_id}/#{vm_name}"] ||= Mutex.new(:reentrant) }
    end

    def self.with_vm_lock(host_id : Int64, vm_name : String, &)
      vm_lock(host_id, vm_name).synchronize { yield }
    end

    def self.enqueue(kind : String, *, host_id : Int64, actor : Audit::Actor | String, vm_id : Int64? = nil, vm_name : String? = nil, params = {} of String => String, command_id : String? = nil, subject : Subject? = nil, slots : Array(Int64)? = nil, &block : DatabaseReporter -> Nil) : Int64
      who = actor.is_a?(String) ? Audit::Actor.new(actor) : actor
      about = subject || Subject.derive(host_id, vm_id, vm_name)
      heavy = slots && !slots.empty? ? slots : nil
      id = Hotdish.db.transaction do |conn|
        row = conn.exec(<<-SQL, host_id, vm_id, vm_name, kind, heavy ? "waiting" : "queued", params.to_json, command_id, who.name, who.source_ip, who.token_name, about.type, about.id, about.label).last_insert_id
          INSERT INTO jobs (host_id, vm_id, vm_name, kind, status, params, command_id, actor, source_ip, token_name, subject_type, subject_id, subject_label)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
          SQL
        Slots.claim(conn, row, heavy) if heavy
        row
      end
      waiting = heavy ? !Slots.admit(id) : false
      reporter = DatabaseReporter.new(id)
      @@mutex.synchronize { @@reporters[id] = reporter }
      @@running.add(1)
      spawn(name: "job-#{id}") { execute(reporter, kind, host_id, vm_name, started: !heavy.nil?, waiting: waiting, &block) }
      id
    end

    def self.adopt_waiting(job : Job, &block : DatabaseReporter -> Nil) : Nil
      reporter = DatabaseReporter.new(job.id)
      @@mutex.synchronize { @@reporters[job.id] = reporter }
      @@running.add(1)
      spawn(name: "job-#{job.id}") { execute(reporter, job.kind, job.host_id, job.vm_name, started: true, waiting: true, &block) }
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
          execute(reporter, job.kind, job.host_id, job.vm_name, resumed: true, &block)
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

    def self.cancel_all : Nil
      reporters = @@mutex.synchronize { @@reporters.values }
      reporters.each { |reporter| reporter.cancelled = true }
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

    record PhaseMark, phase : String, at : Int64

    def self.phases(job_id : Int64) : Array(PhaseMark)
      Hotdish.db.reader.query_all("SELECT phase, at FROM job_phases WHERE job_id = ? ORDER BY rowid", job_id) { |rs| PhaseMark.new(rs.read(String), rs.read(Int64)) }
    end

    def self.set_subject(job_id : Int64, subject : Subject) : Nil
      Hotdish.db.writer.exec("UPDATE jobs SET subject_type = ?, subject_id = ?, subject_label = ? WHERE id = ?", subject.type, subject.id, subject.label, job_id)
    end

    def self.for_subject(type : String, id : Int64, limit : Int32 = 20) : Array(Job)
      Hotdish.db.reader.query_all("SELECT #{Job::COLUMNS} FROM jobs WHERE subject_type = ? AND subject_id = ? ORDER BY created_at DESC, id DESC LIMIT ?", type, id, limit) { |rs| Job.from_rs(rs) }
    end

    def self.for_vm_backups(vm_id : Int64, limit : Int32 = 20) : Array(Job)
      Hotdish.db.reader.query_all("SELECT #{Job::COLUMNS} FROM jobs WHERE subject_type = 'backup' AND subject_id IN (SELECT id FROM backups WHERE vm_id = ?) ORDER BY id DESC LIMIT ?", vm_id, limit) { |rs| Job.from_rs(rs) }
    end

    def self.for_vm(vm_id : Int64, limit : Int32 = 20) : Array(Job)
      Hotdish.db.reader.query_all("SELECT #{Job::COLUMNS} FROM jobs WHERE vm_id = ? OR (subject_type = 'vm' AND subject_id = ?) ORDER BY id DESC LIMIT ?", vm_id, vm_id, limit) { |rs| Job.from_rs(rs) }
    end

    def self.list(limit : Int32 = 50, *, vm_name : String? = nil, status : String? = nil, subject_type : String? = nil, subject_id : Int64? = nil, host_id : Int64? = nil, filter : Filter? = nil) : Array(Job)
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

    def self.waiting_count : Int32
      @@waiting.get
    end

    def self.wait_for_idle(timeout : Time::Span, waiting : Bool = true) : Bool
      deadline = Time.instant + timeout
      while running_count - (waiting ? 0 : waiting_count) > 0
        return false if Time.instant > deadline
        sleep idle_poll
      end
      true
    end

    def self.orphaned : Array(Job)
      Hotdish.db.reader.query_all("SELECT #{Job::COLUMNS} FROM jobs WHERE status IN ('queued', 'running') AND (command_id IS NULL OR command_id NOT LIKE 'agent:%') ORDER BY id") { |rs| Job.from_rs(rs) }
    end

    def self.finish(id : Int64, status : String, error : String? = nil, at : Int64? = nil) : Nil
      Hotdish.db.writer.exec("UPDATE jobs SET status = ?, error = ?, finished_at = COALESCE(?, unixepoch()) WHERE id = ?", status, error, at, id)
      Events.publish("job:#{id}", "status", {status: status, error: error})
    end

    private def self.execute(reporter : DatabaseReporter, kind : String, host_id : Int64, vm_name : String?, resumed : Bool = false, started : Bool = false, waiting : Bool = false, & : DatabaseReporter -> Nil) : Nil
      ::Log.with_context(job_id: reporter.job_id, job_kind: kind, host_id: host_id, vm: vm_name) do
        run(reporter, host_id, vm_name, resumed, started, waiting) { |job_reporter| yield job_reporter }
      end
    end

    private def self.run(reporter : DatabaseReporter, host_id : Int64, vm_name : String?, resumed : Bool, started : Bool, waiting : Bool, & : DatabaseReporter -> Nil) : Nil
      id = reporter.job_id
      if waiting
        wait_for_slot(reporter)
      elsif !resumed && !started
        Hotdish.db.writer.exec("UPDATE jobs SET status = 'running', started_at = unixepoch() WHERE id = ?", id)
      end
      Events.publish(reporter.topic, "status", {status: "running", error: nil}) unless resumed || reporter.cancelled?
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
      Log.error(exception: error) { "job #{reporter.job_id} failed: #{error.message}" }
      reporter.log("failed: #{error.message}")
      finish(reporter.job_id, "failed", error.message)
    ensure
      @@running.sub(1)
      @@mutex.synchronize { @@reporters.delete(reporter.job_id) }
    end

    private def self.wait_for_slot(reporter : DatabaseReporter) : Nil
      id = reporter.job_id
      @@waiting.add(1)
      announced = false
      loop do
        return if reporter.cancelled?
        return if !Runtime.stopping? && Slots.admit(id)
        unless announced
          announced = true
          words = Slots.place(id).try(&.words) || "waiting"
          reporter.log("#{words}. A host runs at most #{Slots.limit} heavy #{Slots.limit == 1 ? "job" : "jobs"} at a time (backups, restores, moves)")
          Events.publish(reporter.topic, "status", {status: "waiting", error: nil})
        end
        sleep Slots.poll
      end
    ensure
      @@waiting.sub(1)
    end
  end
end
