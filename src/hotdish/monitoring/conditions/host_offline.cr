module Hotdish
  module Monitoring
    module Conditions
      class HostOffline < Condition
        def call(rule : Rule, now : Int64) : Findings
          findings = Findings.new
          QuietHosts.new(now, QuietHosts.offline_limit(rule)).call.each do |(id, name, silent)|
            findings.add("host:#{name}", "#{name} hasn't checked in for #{Monitoring.span_text(silent)}", id)
          end
          findings
        end
      end
    end
  end
end
