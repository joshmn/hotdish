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

      def run(subcommand : String) : Shell::Result
        command, args = command([subcommand])
        Shell.run!(command, args, timeout: TIMEOUT)
      end
    end
  end
end
