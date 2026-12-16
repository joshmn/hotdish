module Hotdish
  module Monitoring
    module Conditions
      class CheckFailing < Condition
        DEFAULT_CHECK_RUNS = 3.0

        def call(rule : Rule, now : Int64) : Findings
          threshold = (rule.threshold || DEFAULT_CHECK_RUNS).to_i
          findings = Findings.new
          Checks.all.each do |check|
            next unless check.enabled && check.consecutive_failures >= threshold
            findings.add("check:#{check.id}", "The #{check.kind.upcase} check on #{check.vm_name} (#{check.target}) has failed #{check.consecutive_failures} times in a row: #{check.last_error || "no error text"}", check.host_id)
          end
          findings
        end
      end
    end
  end
end
