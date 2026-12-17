module Hotdish
  module Remote
    class JobCalls
      @reporters = {} of Int64 => Jobs::Reporter
      @local_job_ids = Atomic(Int64).new(0_i64)

      def initialize(@id : Int64, @name : String, @connection : Connection, @mutex : Mutex)
      end

      def apply_job_event(event : Protocol::JobEvent) : Bool
        job_id = event.job_id || return false
        reporter = @mutex.synchronize { @reporters[job_id]? }
        return false unless reporter
        case event.op
        when "log"
          event.line.try { |line| reporter.relay(job_line(event, line)) }
        when "progress"
          event.progress.try { |progress| reporter.progress(progress) }
        end
        true
      end

      def job_line(event : Protocol::JobEvent, line : String) : Jobs::Line
        Jobs::Line.new(line, event.at_ms || Jobs::Line.now_ms, @id, @name, event.ref.try(&.[0, 64]), event.ref ? event.seq : nil)
      end

      def reporter?(job_id : Int64) : Bool
        @mutex.synchronize { @reporters.has_key?(job_id) }
      end

      def job_call(reporter : Jobs::Reporter, method : String, type : T.class, & : Int64 -> _) : T forall T
        with_job(reporter) do |job_id|
          params = yield job_id
          id = Random::Secure.hex(8)
          Jobs.remember_call(job_id, id, method) if reporter.is_a?(Jobs::DatabaseReporter)
          @connection.call(method, params, type, id: id)
        end
      end

      def resume_call(id : String, method : String, reporter : Jobs::Reporter, timeout : Time::Span = Protocol.timeout(method)) : JSON::Any
        with_job(reporter) { |_job_id| @connection.await_call(id, method, timeout) }
      end

      private def with_job(reporter : Jobs::Reporter, & : Int64 -> T) : T forall T
        job_id = reporter.is_a?(Jobs::DatabaseReporter) ? reporter.job_id : @local_job_ids.sub(1) - 1
        @mutex.synchronize { @reporters[job_id] = reporter }
        stop = Channel(Nil).new
        spawn(name: "remote-cancel-#{job_id}") { watch_cancel(job_id, reporter, stop) }
        begin
          yield job_id
        ensure
          stop.close
          @mutex.synchronize { @reporters.delete(job_id) }
        end
      end

      private def watch_cancel(job_id : Int64, reporter : Jobs::Reporter, stop : Channel(Nil)) : Nil
        loop do
          select
          when stop.receive?
            return
          when timeout(1.second)
          end
          next unless reporter.cancelled?
          begin
            @connection.call("cancel_job", Protocol::Params::CancelJob.new(job_id: job_id), Nil)
          rescue Host::AgentUnavailable
            next
          rescue Host::Error
          end
          return
        end
      end
    end
  end
end
