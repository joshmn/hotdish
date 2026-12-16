module Hotdish
  module Monitoring
    module Conditions
      class MdraidDegraded < Condition
        def call(rule : Rule, now : Int64) : Findings
          seen = ObservedHosts.new(now)
          findings = Findings.new(seen.scope)
          seen.entries.each do |entry|
            entry.stats.raid.each do |array|
              findings.add("host:#{entry.host.name}:#{array.name}", "RAID array #{array.name} on #{entry.host.name} is degraded (#{array.state})", entry.host.id) if array.degraded
            end
          end
          findings
        end
      end
    end
  end
end
