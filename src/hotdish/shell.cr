require "log"

module Hotdish
  module Shell
    Log = ::Log.for("shell")

    record Result, command : String, args : Array(String), stdout : String, stderr : String, exit_code : Int32, duration : Time::Span do
      def success? : Bool
        exit_code == 0
      end
    end

    class Error < Exception
      getter result : Result

      def initialize(@result : Result)
        detail = result.stderr.strip.presence || result.stdout.strip.presence || "no output"
        super("#{result.command} exited #{result.exit_code}: #{detail.lines.last(5).join(" ")}")
      end
    end

    abstract class Runner
      abstract def run(command : String, args : Array(String), input : String?, env : Hash(String, String)?) : Result

      def run(command : String, args : Array(String), input : String?, env : Hash(String, String)?, timeout : Time::Span?) : Result
        run(command, args, input, env)
      end
    end

    class ProcessRunner < Runner
      def run(command : String, args : Array(String), input : String?, env : Hash(String, String)?) : Result
        run(command, args, input, env, nil)
      end

      def run(command : String, args : Array(String), input : String?, env : Hash(String, String)?, timeout : Time::Span?) : Result
        started = Time.monotonic
        stdout = IO::Memory.new
        stderr = IO::Memory.new
        stdin = input ? IO::Memory.new(input) : Process::Redirect::Close
        begin
          process = Process.new(command, args, env: env, input: stdin, output: stdout, error: stderr)
        rescue error : File::NotFoundError | IO::Error
          return Result.new(command, args, "", error.message || "couldn't start", 127, Time.monotonic - started)
        end
        finished = Channel(Process::Status).new(1)
        spawn(name: "shell-wait") { finished.send(process.wait) }
        if limit = timeout
          select
          when status = finished.receive
            code = exit_code(status)
            Result.new(command, args, stdout.to_s, stderr.to_s, code, Time.monotonic - started)
          when timeout(limit)
            process.signal(Signal::KILL) rescue nil
            finished.receive
            Result.new(command, args, stdout.to_s, stderr.to_s + "\ntimed out after #{limit.total_seconds.to_i}s", 124, Time.monotonic - started)
          end
        else
          code = exit_code(finished.receive)
          Result.new(command, args, stdout.to_s, stderr.to_s, code, Time.monotonic - started)
        end
      end

      private def exit_code(status : Process::Status) : Int32
        status.normal_exit? ? status.exit_code : 128 + (status.signal_exit? ? status.exit_signal.value : 0)
      end
    end

    class_property runner : Runner = ProcessRunner.new

    def self.run(command : String, args : Array(String) = [] of String, *, input : String? = nil, env : Hash(String, String)? = nil, redact : Enumerable(String) = [] of String, timeout : Time::Span? = nil) : Result
      result = runner.run(command, args, input, env, timeout)
      log_result(result, redact)
      result
    end

    def self.run!(command : String, args : Array(String) = [] of String, *, input : String? = nil, env : Hash(String, String)? = nil, redact : Enumerable(String) = [] of String, timeout : Time::Span? = nil) : Result
      result = run(command, args, input: input, env: env, redact: redact, timeout: timeout)
      raise Error.new(redacted(result, redact)) unless result.success?
      result
    end

    def self.redact(text : String, secrets : Enumerable(String)) : String
      secrets.reduce(text) { |memo, secret| secret.empty? ? memo : memo.gsub(secret, "[redacted]") }
    end

    private def self.redacted(result : Result, secrets : Enumerable(String)) : Result
      Result.new(
        result.command,
        result.args.map { |arg| redact(arg, secrets) },
        redact(result.stdout, secrets),
        redact(result.stderr, secrets),
        result.exit_code,
        result.duration
      )
    end

    private def self.log_result(result : Result, secrets : Enumerable(String)) : Nil
      args = result.args.map { |arg| redact(arg, secrets) }.join(" ")
      if result.success?
        Log.debug &.emit("ran #{result.command}", args: args, exit_code: result.exit_code, duration_ms: result.duration.total_milliseconds.round(1))
      else
        Log.info &.emit("ran #{result.command}", args: args, exit_code: result.exit_code, duration_ms: result.duration.total_milliseconds.round(1))
      end
    end
  end
end
