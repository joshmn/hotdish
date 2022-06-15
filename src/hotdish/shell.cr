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
    end

    class ProcessRunner < Runner
      def run(command : String, args : Array(String), input : String?, env : Hash(String, String)?) : Result
        started = Time.monotonic
        stdout = IO::Memory.new
        stderr = IO::Memory.new
        stdin = input ? IO::Memory.new(input) : Process::Redirect::Close
        begin
          status = Process.run(command, args, env: env, input: stdin, output: stdout, error: stderr)
          Result.new(command, args, stdout.to_s, stderr.to_s, status.exit_code, Time.monotonic - started)
        rescue error : File::NotFoundError | IO::Error
          Result.new(command, args, "", error.message || "couldn't start", 127, Time.monotonic - started)
        end
      end
    end

    class_property runner : Runner = ProcessRunner.new

    def self.run(command : String, args : Array(String) = [] of String, *, input : String? = nil, env : Hash(String, String)? = nil, redact : Enumerable(String) = [] of String) : Result
      result = runner.run(command, args, input, env)
      log_result(result, redact)
      result
    end

    def self.run!(command : String, args : Array(String) = [] of String, *, input : String? = nil, env : Hash(String, String)? = nil, redact : Enumerable(String) = [] of String) : Result
      result = run(command, args, input: input, env: env, redact: redact)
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
      Log.info &.emit("ran #{result.command}",
        args: args,
        exit_code: result.exit_code,
        duration_ms: result.duration.total_milliseconds.round(1))
    end
  end
end
