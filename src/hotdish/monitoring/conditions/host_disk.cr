module Hotdish
  module Monitoring
    module Conditions
      class HostDisk < Condition
        DEFAULT_DISK_PERCENT = 85.0

        def call(rule : Rule, now : Int64) : Findings
          threshold = rule.threshold || DEFAULT_DISK_PERCENT
          seen = ObservedHosts.new(now)
          findings = Findings.new(seen.scope)
          seen.entries.each do |entry|
            entry.stats.disks.each do |disk|
              findings.keep("host:#{entry.host.name}:#{disk.mount}") if disk.percent > threshold - PERCENT_BAND
              next unless disk.percent > threshold
              findings.add("host:#{entry.host.name}:#{disk.mount}", "#{disk.mount} on #{entry.host.name} is #{Monitoring.number_text(disk.percent)}% full (limit #{Monitoring.number_text(threshold)}%)", entry.host.id)
            end
          end
          findings
        end
      end
    end
  end
end
