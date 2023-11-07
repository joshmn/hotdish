require "./client"
require "./progress_line"

module Hotdish
  module CLI
    class Waiter
      POLL_INTERVAL = 3.seconds
      FINISHED      = {"succeeded", "failed", "cancelled"}
      MAX_FAILURES  = 10

      getter job : JSON::Any? = nil

      def initialize(@client : Client, @job_id : Int64, @out : IO = STDOUT, @tty : Bool = STDOUT.tty?, @interval : Time::Span = POLL_INTERVAL)
        @last_width = 0
        @last_phase = ""
        @last_line = ""
        @result = nil.as(Bool?)
        @error = nil.as(String?)
        @failures = 0
      end

      def run : Bool
        messages = Channel(String).new(256)
        open_socket(messages)
        poll
        while @result.nil?
          if messages.closed?
            sleep @interval
            poll
          else
            select
            when text = messages.receive?
              handle(text) if text
            when timeout(@interval)
              poll
            end
          end
        end
        capture_final_job
        clear_line
        @out.puts "job #{@job_id} #{@result ? "succeeded" : "failed#{@error ? ": #{@error}" : ""}"}"
        @result == true
      end

      private def open_socket(messages : Channel(String)) : Nil
        uri = @client.websocket_uri("/ws")
        socket = HTTP::WebSocket.new(uri, @client.auth_headers)
        socket.on_message { |text| messages.send(text) }
        socket.on_close { |_code, _reason| messages.close }
        socket.send({op: "subscribe", topic: "job:#{@job_id}"}.to_json)
        spawn(name: "cli-wait-socket") do
          socket.run
        rescue IO::Error
          messages.close unless messages.closed?
        end
      rescue error : IO::Error | Socket::Error
        STDERR.puts "couldn't open the live connection (#{error.message}), checking the job by polling instead"
      end

      private def handle(text : String) : Nil
        message = JSON.parse(text)
        return unless message["topic"]?.try(&.as_s?) == "job:#{@job_id}"
        data = message["data"]? || return
        case message["type"]?.try(&.as_s?)
        when "progress"
          line = ProgressLine.from_event(data)
          draw(data["phase"]?.try(&.as_s?) || "", line) if line
        when "log"
          data["line"]?.try(&.as_s?).try { |line| print_log(line) }
        when "status"
          finish(data["status"]?.try(&.as_s?), data["error"]?.try(&.as_s?))
        end
      rescue JSON::ParseException
        nil
      end

      private def poll : Nil
        job = fetch_job
        @failures = 0
        @job = job
        phase = job["phase"]?.try(&.as_s?)
        if phase
          line = ProgressLine.from_event(job)
          draw(phase, line) if line
        end
        finish(job["status"]?.try(&.as_s?), job["error"]?.try(&.as_s?))
      rescue error : ApiError
        raise Failure.new(error.message) if error.status.in?(401, 403)
        give_up_after_failures("the panel answered #{error.status} when asked about job #{@job_id}")
      rescue ConnectionError
        give_up_after_failures("couldn't reach the panel to check job #{@job_id}")
      end

      private def fetch_job : JSON::Any
        response = @client.get("/api/v1/jobs/#{@job_id}")
        response["job"]? || response
      end

      private def give_up_after_failures(reason : String) : Nil
        @failures += 1
        return if @failures < MAX_FAILURES
        raise Failure.new("#{reason}, giving up after #{MAX_FAILURES} tries. the job may still be running, check on it in the panel or with hotdish vm list")
      end

      private def capture_final_job : Nil
        @job = fetch_job
      rescue ApiError | ConnectionError
        nil
      end

      private def finish(status : String?, error : String?) : Nil
        return unless status && FINISHED.includes?(status)
        @error = error
        @result = status == "succeeded"
      end

      private def draw(phase : String, line : String) : Nil
        return if line == @last_line
        @last_line = line
        if @tty
          @out.print "\r#{line}#{" " * Math.max(0, @last_width - line.size)}"
          @out.flush
          @last_width = line.size
        elsif phase != @last_phase
          @out.puts line
        end
        @last_phase = phase
      end

      private def print_log(line : String) : Nil
        clear_line
        @out.puts line
        @last_line = ""
      end

      private def clear_line : Nil
        return unless @tty && @last_width > 0
        @out.print "\r#{" " * @last_width}\r"
        @last_width = 0
      end
    end
  end
end
