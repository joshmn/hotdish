require "../host"
require "./guest_agent"

module Hotdish
  class LocalHost < Host
    class GuestCommands
      GRACE = 30.seconds

      def initialize(@agent : GuestAgent)
      end

      def run(name : String, argv : Array(String), timeout : Time::Span, reporter : Jobs::Reporter?, redact : Array(String) = [] of String) : HostTypes::ExecResult
        wrapped = ["timeout", "--kill-after=10", timeout.total_seconds.to_i.to_s] + argv
        @agent.exec(name, wrapped, timeout: timeout + GRACE, redact: redact, reporter: reporter)
      end
    end
  end
end
