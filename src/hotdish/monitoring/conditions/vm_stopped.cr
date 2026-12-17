module Hotdish
  module Monitoring
    module Conditions
      class VmStopped < Condition
        def call(rule : Rule, now : Int64) : Findings
          subjects = VMSubjects.new(now)
          findings = Findings.new(subjects.scope)
          subjects.expected_running.each do |(host_id, name)|
            state = Monitoring.store.vm_state(host_id, name)
            unless state
              findings.keep("vm:#{name}")
              next
            end
            since = Monitoring.store.vm_down_since(host_id, name)
            next unless since
            down_for = now - since
            if down_for >= rule.duration_seconds
              findings.add("vm:#{name}", "#{name} should be running but has been down for #{Monitoring.span_text(down_for)}", host_id)
            else
              findings.keep("vm:#{name}")
            end
          end
          findings
        end
      end
    end
  end
end
