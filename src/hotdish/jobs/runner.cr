require "./job"
require "./database_reporter"
require "./repository"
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

    class Runner
      @reporters = {} of Int64 => DatabaseReporter
      @vm_locks = {} of String => Mutex
      @running = Atomic(Int32).new(0)
      @waiting = Atomic(Int32).new(0)
      @mutex = Mutex.new

      def vm_lock(host_id : Int64, vm_name : String) : Mutex
        @mutex.synchronize { @vm_locks["#{host_id}/#{vm_name}"] ||= Mutex.new(:reentrant) }
      end

      def with_vm_lock(host_id : Int64, vm_name : String, & : -> T) : T forall T
        vm_lock(host_id, vm_name).synchronize { yield }
      end

      def enqueue(kind : String, *, host_id : Int64, actor : Audit::Actor | String, vm_id : Int64? = nil, vm_name : String? = nil, params = {} of String => String, command_id : String? = nil, subject : Subject? = nil, slots : Array(Int64)? = nil, &block : DatabaseReporter -> Nil) : Int64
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
        @mutex.synchronize { @reporters[id] = reporter }
        @running.add(1)
        spawn(name: "job-#{id}") { execute(reporter, kind, host_id, vm_name, started: !heavy.nil?, waiting: waiting, &block) }
        id
      end

      def adopt_waiting(job : Job, &block : DatabaseReporter -> Nil) : Nil
        reporter = DatabaseReporter.new(job.id)
        @mutex.synchronize { @reporters[job.id] = reporter }
        @running.add(1)
        spawn(name: "job-#{job.id}") { execute(reporter, job.kind, job.host_id, job.vm_name, started: true, waiting: true, &block) }
      end

      def resume(job : Job, handler : Resume::Handler, &block : DatabaseReporter -> Nil) : Nil
        reporter = DatabaseReporter.new(job.id)
        Resume.hold(job.id)
        @mutex.synchronize { @reporters[job.id] = reporter }
        @running.add(1)
        begin
          handler.claim.try(&.call(job))
        rescue error
          Resume.release(job.id)
          @mutex.synchronize { @reporters.delete(job.id) }
          @running.sub(1)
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

      def cancel_all : Nil
        reporters = @mutex.synchronize { @reporters.values }
        reporters.each { |reporter| reporter.cancelled = true }
      end

      def cancel(id : Int64) : Bool
        reporter = @mutex.synchronize { @reporters[id]? }
        return false unless reporter
        reporter.cancelled = true
        reporter.log("cancel requested")
        true
      end

      def running_count : Int32
        @running.get
      end

      def waiting_count : Int32
        @waiting.get
      end

      def wait_for_idle(timeout : Time::Span, waiting : Bool = true) : Bool
        deadline = Time.instant + timeout
        while running_count - (waiting ? 0 : waiting_count) > 0
          return false if Time.instant > deadline
          sleep Jobs.idle_poll
        end
        true
      end

      private def execute(reporter : DatabaseReporter, kind : String, host_id : Int64, vm_name : String?, resumed : Bool = false, started : Bool = false, waiting : Bool = false, & : DatabaseReporter -> Nil) : Nil
        ::Log.with_context(job_id: reporter.job_id, job_kind: kind, host_id: host_id, vm: vm_name) do
          run(reporter, host_id, vm_name, resumed, started, waiting) { |job_reporter| yield job_reporter }
        end
      end

      private def run(reporter : DatabaseReporter, host_id : Int64, vm_name : String?, resumed : Bool, started : Bool, waiting : Bool, & : DatabaseReporter -> Nil) : Nil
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
        Repository.new.finish(id, "succeeded")
      rescue Settled
      rescue Cancelled
        reporter.log("cancelled")
        Repository.new.finish(reporter.job_id, "cancelled")
      rescue error
        Log.error(exception: error) { "job #{reporter.job_id} failed: #{error.message}" }
        reporter.log("failed: #{error.message}")
        Repository.new.finish(reporter.job_id, "failed", error.message)
      ensure
        @running.sub(1)
        @mutex.synchronize { @reporters.delete(reporter.job_id) }
      end

      private def wait_for_slot(reporter : DatabaseReporter) : Nil
        id = reporter.job_id
        @waiting.add(1)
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
        @waiting.sub(1)
      end
    end

    def self.vm_lock(host_id : Int64, vm_name : String) : Mutex
      Hotdish.application.jobs.vm_lock(host_id, vm_name)
    end

    def self.with_vm_lock(host_id : Int64, vm_name : String, & : -> T) : T forall T
      Hotdish.application.jobs.with_vm_lock(host_id, vm_name) { yield }
    end

    def self.enqueue(kind : String, *, host_id : Int64, actor : Audit::Actor | String, vm_id : Int64? = nil, vm_name : String? = nil, params = {} of String => String, command_id : String? = nil, subject : Subject? = nil, slots : Array(Int64)? = nil, &block : DatabaseReporter -> Nil) : Int64
      Hotdish.application.jobs.enqueue(kind, host_id: host_id, actor: actor, vm_id: vm_id, vm_name: vm_name, params: params, command_id: command_id, subject: subject, slots: slots, &block)
    end

    def self.adopt_waiting(job : Job, &block : DatabaseReporter -> Nil) : Nil
      Hotdish.application.jobs.adopt_waiting(job, &block)
    end

    def self.resume(job : Job, handler : Resume::Handler, &block : DatabaseReporter -> Nil) : Nil
      Hotdish.application.jobs.resume(job, handler, &block)
    end

    def self.remember_call(job_id : Int64, call_id : String, method : String) : Nil
      Repository.new.remember_call(job_id, call_id, method)
    end

    def self.remote_call(job_id : Int64) : {String, String}?
      Repository.new.remote_call(job_id)
    end

    def self.cancel_all : Nil
      Hotdish.application.jobs.cancel_all
    end

    def self.cancel(id : Int64) : Bool
      Hotdish.application.jobs.cancel(id)
    end

    def self.find(id : Int64) : Job?
      Repository.new.find(id)
    end

    record PhaseMark, phase : String, at : Int64

    def self.phases(job_id : Int64) : Array(PhaseMark)
      Repository.new.phases(job_id)
    end

    def self.set_subject(job_id : Int64, subject : Subject) : Nil
      Repository.new.set_subject(job_id, subject)
    end

    def self.for_subject(type : String, id : Int64, limit : Int32 = 20) : Array(Job)
      Repository.new.for_subject(type, id, limit)
    end

    def self.for_vm_backups(vm_id : Int64, limit : Int32 = 20) : Array(Job)
      Repository.new.for_vm_backups(vm_id, limit)
    end

    def self.for_vm(vm_id : Int64, limit : Int32 = 20) : Array(Job)
      Repository.new.for_vm(vm_id, limit)
    end

    def self.list(limit : Int32 = 50, *, vm_name : String? = nil, status : String? = nil, subject_type : String? = nil, subject_id : Int64? = nil, host_id : Int64? = nil, filter : Filter? = nil) : Array(Job)
      Repository.new.list(limit, vm_name: vm_name, status: status, subject_type: subject_type, subject_id: subject_id, host_id: host_id, filter: filter)
    end

    def self.recent(limit : Int32 = 50, vm_id : Int64? = nil) : Array(Job)
      Repository.new.recent(limit, vm_id)
    end

    def self.running_count : Int32
      Hotdish.application.jobs.running_count
    end

    def self.waiting_count : Int32
      Hotdish.application.jobs.waiting_count
    end

    def self.wait_for_idle(timeout : Time::Span, waiting : Bool = true) : Bool
      Hotdish.application.jobs.wait_for_idle(timeout, waiting)
    end

    def self.orphaned : Array(Job)
      Repository.new.orphaned
    end

    def self.finish(id : Int64, status : String, error : String? = nil, at : Int64? = nil) : Nil
      Repository.new.finish(id, status, error, at)
    end
  end
end
