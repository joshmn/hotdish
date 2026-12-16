module Hotdish
  module Monitoring
    module Conditions
      class IpPoolLow < Condition
        DEFAULT_POOL_FREE = 2.0

        def call(rule : Rule, now : Int64) : Findings
          threshold = rule.threshold || DEFAULT_POOL_FREE
          scope = Hotdish.db.reader.query_all("SELECT id FROM hosts", as: Int64).to_set
          findings = Findings.new(scope)
          rows = Hotdish.db.reader.query_all("SELECT DISTINCT h.id, h.name FROM subnets s JOIN hosts h ON h.id = s.host_id") { |rs| {rs.read(Int64), rs.read(String)} }
          rows.each do |(host_id, host_name)|
            free = VMs::IpPool.free_count(host_id)
            next unless free < threshold
            findings.add("host:#{host_name}", "The IP pool on #{host_name} has only #{free} free address#{free == 1 ? "" : "es"} left (limit #{Monitoring.number_text(threshold)})", host_id)
          rescue error
            scope.delete(host_id)
            Log.warn(exception: error) { "couldn't count free addresses on host #{host_id}" }
          end
          findings
        end
      end
    end
  end
end
