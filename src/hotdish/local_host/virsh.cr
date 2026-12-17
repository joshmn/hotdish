require "../shell"
require "../host"

module Hotdish
  class LocalHost < Host
    module Virsh
      CONNECT_URI     = "qemu:///system"
      ENVIRONMENT     = {"LC_ALL" => "C", "LANG" => "C", "XDG_CACHE_HOME" => "/tmp", "VIRSH_HISTSIZE" => "0"}
      QUICK           = 10.seconds
      DEFAULT_TIMEOUT = 30.seconds
      PROMPT          = "virsh # "
      NAME_PATTERN    = /\A[a-z][a-z0-9-]{0,62}\z/

      def self.ignoring_not_running(result : Shell::Result) : Nil
        return if result.success? || result.stderr.includes?("not running") || result.stderr.includes?("not valid")
        raise Virsh.failure(result)
      end

      def self.run(args : Array(String), input : String? = nil, redact : Enumerable(String) = [] of String, timeout : Time::Span = DEFAULT_TIMEOUT) : Shell::Result
        Shell.run("virsh", ["-c", CONNECT_URI] + args, input: input, env: ENVIRONMENT, redact: redact, timeout: timeout)
      end

      def self.run!(args : Array(String), input : String? = nil, redact : Enumerable(String) = [] of String, timeout : Time::Span = DEFAULT_TIMEOUT) : Shell::Result
        result = run(args, input, redact, timeout)
        raise failure(result, redact) unless result.success?
        result
      end

      def self.agent_command(name : String, command : String, wait : Int32, redact : Enumerable(String) = [] of String, timeout : Time::Span = DEFAULT_TIMEOUT) : Shell::Result
        raise Host::Error.new("#{name} isn't a valid VM name") unless NAME_PATTERN.matches?(name)
        safe = command.gsub("'", "\\u0027")
        raise Host::Error.new("the guest agent command has a line break in it") if safe.includes?('\n') || safe.includes?('\r')
        input = "qemu-agent-command #{name} --timeout #{wait} '#{safe}'\nquit\n"
        result = Shell.run("virsh", ["-q", "-c", CONNECT_URI], input: input, env: ENVIRONMENT, redact: redact, timeout: timeout)
        return result unless result.success?
        error_text = result.stderr.lines.reject { |line| line.includes?(".cache/libvirt") || line.strip.empty? }.join("\n").strip
        body = result.stdout.partition("#{PROMPT}quit")[0].partition("\n")[2].strip
        if body.empty? && error_text.includes?("error:")
          return Shell::Result.new(result.command, result.args, "", error_text, 1, result.duration)
        end
        Shell::Result.new(result.command, result.args, body, error_text, 0, result.duration)
      end

      def self.failure(result : Shell::Result, redact : Enumerable(String) = [] of String) : Host::Error
        detail = Shell.redact(result.stderr.strip.presence || result.stdout.strip.presence || "no output", redact)
        message = "virsh #{args_summary(result.args, redact)} failed: #{detail.lines.last(3).join(" ")}"
        not_found?(detail) ? Host::NotFound.new(message) : Host::Error.new(message)
      end

      def self.not_found?(text : String) : Bool
        text.includes?("failed to get domain") || text.includes?("Domain not found")
      end

      private def self.args_summary(args : Array(String), redact : Enumerable(String)) : String
        args.reject { |arg| arg.starts_with?("{") }.first(4).map { |arg| Shell.redact(arg, redact) }.join(" ")
      end
    end
  end
end
