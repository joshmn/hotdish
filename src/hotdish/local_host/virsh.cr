require "../shell"
require "../host"

module Hotdish
  class LocalHost < Host
    module Virsh
      CONNECT_URI = "qemu:///system"
      ENVIRONMENT = {"LC_ALL" => "C", "LANG" => "C"}

      def self.run(args : Array(String), input : String? = nil, redact : Enumerable(String) = [] of String) : Shell::Result
        Shell.run("virsh", ["-c", CONNECT_URI] + args, input: input, env: ENVIRONMENT, redact: redact)
      end

      def self.run!(args : Array(String), input : String? = nil, redact : Enumerable(String) = [] of String) : Shell::Result
        result = run(args, input, redact)
        raise failure(result, redact) unless result.success?
        result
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
