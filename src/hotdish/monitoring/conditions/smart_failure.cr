module Hotdish
  module Monitoring
    module Conditions
      class SmartFailure < Condition
        def call(rule : Rule, now : Int64) : Findings
          scope = Set(Int64).new
          findings = Findings.new(scope)
          Hosts.all.each do |host|
            reports = Monitoring.store.smart(host.id).try(&.reports)
            next unless reports
            scope << host.id
            reports.reject(&.healthy).each do |report|
              findings.add("host:#{host.name}:#{report.device}", "#{report.device} on #{host.name} is failing its SMART health check: #{report.summary}", host.id)
            end
          end
          findings
        end
      end
    end
  end
end
