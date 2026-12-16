module Hotdish
  module Monitoring
    module Conditions
      class LibvirtdDown < Condition
        def call(rule : Rule, now : Int64) : Findings
          seen = ObservedHosts.new(now)
          findings = Findings.new(seen.scope)
          seen.entries.each do |entry|
            findings.add("host:#{entry.host.name}", "libvirtd isn't running on #{entry.host.name}", entry.host.id) unless entry.stats.libvirtd_up
          end
          findings
        end
      end
    end
  end
end
