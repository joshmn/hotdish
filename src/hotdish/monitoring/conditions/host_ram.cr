module Hotdish
  module Monitoring
    module Conditions
      class HostRam < Condition
        DEFAULT_RAM_PERCENT = 90.0

        def call(rule : Rule, now : Int64) : Findings
          threshold = rule.threshold || DEFAULT_RAM_PERCENT
          duration = rule.duration_seconds.to_i64
          slop = ObservedHosts.sample_slop
          seen = ObservedHosts.new(now)
          findings = Findings.new(seen.scope)
          seen.entries.each do |entry|
            subject = "host:#{entry.host.name}"
            current = entry.stats.memory_percent
            findings.keep(subject) if current > threshold - PERCENT_BAND
            next unless current > threshold
            points = Monitoring.store.window(entry.host.id, "host", "mem", now - duration)
            sustained = duration == 0 || (!points.empty? && points.first[0] <= now - duration + slop && points.all? { |(_, value)| value > threshold })
            next unless sustained
            findings.add(subject, "RAM on #{entry.host.name} is #{Monitoring.number_text(current)}% used, over the #{Monitoring.number_text(threshold)}% limit#{duration == 0 ? "" : " for #{Monitoring.span_text(duration)}"}", entry.host.id)
          end
          findings
        end
      end
    end
  end
end
