require "../host"
require "../paths"
require "../shell"

module Hotdish
  class LocalHost < Host
    class HelperCommand
      TIMEOUT = 60.seconds
      property sudo : Array(String) = ["sudo", "-n"]

      def command(subcommand : Array(String)) : {String, Array(String)}
        full = sudo + [Paths.helper] + subcommand
        {full.first, full[1..]}
      end

      def call(subcommand : Array(String), failure : String, timeout : Time::Span = TIMEOUT, *, last_error : Bool = true, prefix_error : Bool = false) : String
        executable, args = command(subcommand)
        result = Shell.run(executable, args, timeout: timeout)
        return result.stdout.strip if result.success?
        message = result.stderr.strip
        message = message.lines.last? || "" if last_error
        reason = message.lchop("hotdish-helper: ").presence
        raise Error.new(failure) unless reason
        raise Error.new(prefix_error ? "#{failure}: #{reason}" : reason)
      end

      def run(subcommand : String) : Shell::Result
        command, args = command([subcommand])
        Shell.run!(command, args, timeout: TIMEOUT)
      end
    end
  end
end
