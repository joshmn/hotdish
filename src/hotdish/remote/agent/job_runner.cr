require "./reporter"

module Hotdish
  module Remote
    module Agent
      class JobRunner
        @jobs = {} of Int64 => JobReporter
        @mutex = Mutex.new

        def initialize(@live : Proc(Protocol::JobEvent, Nil), @persist : Proc(Protocol::JobEvent, Nil))
        end

        def cancel(job_id : Int64) : Bool
          reporter = @mutex.synchronize { @jobs[job_id]? }
          return false unless reporter
          reporter.cancelled = true
          reporter.log("cancel requested")
          true
        end

        def running_jobs : Int32
          @mutex.synchronize { @jobs.size }
        end

        def running_job_names : Array(String)
          @mutex.synchronize do
            @jobs.map do |job_id, reporter|
              [reporter.kind, reporter.vm_name, "job #{job_id}"].compact.join(" ")
            end
          end
        end

        def move_step(job_id : Int64, kind : String, vm_name : String, probe : Bool, & : JobReporter -> T) : T forall T
          quiet = ->(_event : Protocol::JobEvent) { }
          return yield JobReporter.new(nil, kind, vm_name, quiet, quiet) if probe || job_id <= 0
          reporter = JobReporter.new(job_id, kind, vm_name, @live, quiet)
          @mutex.synchronize { @jobs[job_id] = reporter }
          begin
            yield reporter
          ensure
            @mutex.synchronize { @jobs.delete(job_id) if @jobs[job_id]?.same?(reporter) }
            @persist.call(Protocol::JobEvent.new("lines", job_id, ref: reporter.ref, lines: reporter.entries.to_a)) unless reporter.entries.empty?
          end
        end

        def job(job_id : Int64, kind : String, vm_name : String?, & : JobReporter -> T) : T forall T
          reporter = JobReporter.new(job_id, kind, vm_name, @live, @persist)
          @mutex.synchronize { @jobs[job_id] = reporter }
          begin
            result = yield reporter
            reporter.finish("succeeded", result: Dispatcher.result_json(result))
            result
          rescue error : Jobs::Cancelled
            reporter.finish("cancelled")
            raise error
          rescue error
            reporter.finish("failed", error.message)
            raise error
          ensure
            @mutex.synchronize { @jobs.delete(job_id) }
          end
        end
      end
    end
  end
end
