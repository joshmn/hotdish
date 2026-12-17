module Hotdish
  module Monitoring
    module Conditions
      class AgentUnresponsive < Condition
        def call(rule : Rule, now : Int64) : Findings
          subjects = VMSubjects.new(now)
          findings = Findings.new(subjects.scope)
          subjects.for_agents.each do |(host_id, name)|
            vm_state = Monitoring.store.vm_state(host_id, name)
            agent = Monitoring.store.agent_state(host_id, name)
            if agent.nil?
              findings.keep("vm:#{name}") if vm_state.nil? || vm_state.up
              next
            end
            since = Monitoring.store.agent_bad_since(host_id, name)
            next unless since
            silent_for = now - since
            if silent_for >= rule.duration_seconds
              findings.add("vm:#{name}", "The guest agent on #{name} hasn't answered for #{Monitoring.span_text(silent_for)}", host_id)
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
