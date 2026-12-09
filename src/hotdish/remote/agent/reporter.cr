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
        getter entries = Deque(Protocol::LogLine).new
        property ref : String
        property started_at : Int64
        property? cancelled : Bool = false
        getter? announced : Bool = false

        def initialize(@job_id : Int64?, @kind : String?, @vm_name : String?, @live : Proc(Protocol::JobEvent, Nil), @persist : Proc(Protocol::JobEvent, Nil))
          @started_at = Remote.now
          @ref = Random::Secure.hex(8)
          @size = 0
          @seq = 0_i64
        end

        def announce : Nil
          return if @job_id || @announced
          @announced = true
          @persist.call(Protocol::JobEvent.new("start", nil, kind: @kind, vm_name: @vm_name, ref: @ref, started_at: @started_at))
        end

        def log(line : String) : Nil
          @seq += 1
          entry = Protocol::LogLine.new(@seq, Time.utc.to_unix_ms, line)
          @entries << entry
          @size += line.bytesize + 1
          while @size > LOG_LIMIT && @entries.size > 1
            @size -= @entries.shift.line.bytesize + 1
          end
          @live.call(Protocol::JobEvent.new("log", @job_id, line: line, ref: @ref, seq: entry.seq, at_ms: entry.at_ms)) if live?
        end

        def progress(progress : Jobs::Progress) : Nil
          @live.call(Protocol::JobEvent.new("progress", @job_id, progress: progress, ref: @ref)) if live?
        end

        def lines : Array(String)
          @entries.map(&.line)
        end

        def text : String
          return "" if @entries.empty?
          String.build do |io|
            @entries.each { |entry| io << Time.unix_ms(entry.at_ms).to_local.to_s("%H:%M:%S") << ' ' << entry.line << '\n' }
          end
        end

        def finish(status : String, error : String? = nil, result : JSON::Any? = nil) : Nil
          @persist.call(Protocol::JobEvent.new("status", @job_id, status: status, error: error, log: text, kind: @kind, vm_name: @vm_name, ref: @ref, result: result, started_at: @started_at, finished_at: Remote.now, lines: @entries.to_a))
        end

        private def live? : Bool
          !@job_id.nil? || @announced
        end
      end
    end
  end
end
