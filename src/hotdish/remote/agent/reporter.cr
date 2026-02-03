require "../remote"
require "../protocol"

module Hotdish
  module Remote
    module Agent
      class JobReporter < Jobs::Reporter
        LOG_LIMIT = 256 * 1024

        getter job_id : Int64?
        getter kind : String?
        getter vm_name : String?
        getter lines = [] of String
        property? cancelled : Bool = false

        def initialize(@job_id : Int64?, @kind : String?, @vm_name : String?, @live : Proc(Protocol::JobEvent, Nil), @persist : Proc(Protocol::JobEvent, Nil))
          @started_at = Remote.now
          @ref = Random::Secure.hex(8)
          @size = 0
        end

        def log(line : String) : Nil
          stamped = "#{Time.local.to_s("%H:%M:%S")} #{line}"
          @size += stamped.bytesize + 1
          @lines << stamped
          while @size > LOG_LIMIT && @lines.size > 1
            @size -= @lines.shift.bytesize + 1
          end
          @live.call(Protocol::JobEvent.new("log", @job_id, line: line)) if @job_id
        end

        def progress(progress : Jobs::Progress) : Nil
          @live.call(Protocol::JobEvent.new("progress", @job_id, progress: progress)) if @job_id
        end

        def text : String
          @lines.empty? ? "" : @lines.join("\n") + "\n"
        end

        def finish(status : String, error : String? = nil, result : JSON::Any? = nil) : Nil
          @persist.call(Protocol::JobEvent.new("status", @job_id, status: status, error: error, log: text, kind: @kind, vm_name: @vm_name, ref: @ref, result: result, started_at: @started_at, finished_at: Remote.now))
        end
      end
    end
  end
end
