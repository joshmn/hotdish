require "./monitoring"

module Hotdish
  module Monitoring
    module Engine
      LOCAL_RULES = %w(host_disk host_ram smart_failure vm_stopped agent_unresponsive check_failing ip_pool_low libvirtd_down mdraid_degraded host_offline)

      FRESH_SECONDS        =   30_i64
      SAMPLE_SLOP          =    4_i64
      SMART_REFRESH        = 3600_i64
      SMART_RETRY          =  300_i64
      SMART_TIMEOUT        = 30.seconds
      DEFAULT_DISK_PERCENT =  85.0
      DEFAULT_RAM_PERCENT  =  90.0
      DEFAULT_CHECK_RUNS   =   3.0
      DEFAULT_POOL_FREE    =   2.0
      DEFAULT_OFFLINE      = 120.0

      class Findings
        getter bad = {} of String => {String, Int64?}
        getter hold = Set(String).new
        getter scope : Set(Int64)? = nil

        def initialize(@scope : Set(Int64)? = nil)
        end

        def add(subject : String, message : String, host_id : Int64? = nil) : Nil
          @bad[subject] = {message, host_id}
        end

        def keep(subject : String) : Nil
          @hold << subject
        end
      end

      record Observed, host : Host, stats : HostTypes::HostStats

      def self.run_loops : Nil
        Runtime.every(30.seconds, "monitoring-alerts") { tick }
      end

      def self.tick : Nil
        run
        Alerts.renotify
      end

      def self.run : Nil
        now = Monitoring.now_unix
        rules = Rules.all.to_h { |rule| {rule.key, rule} }
        LOCAL_RULES.each do |key|
          rule = rules[key]?
          next unless rule
          begin
            if rule.enabled
              reconcile(key, evaluate(rule, now))
            else
              Alerts.firing_for(key).each { |alert| Alerts.resolve(key, alert.subject) }
            end
          rescue error
            Log.warn(exception: error) { "evaluating #{key} failed" }
          end
        end
      end

      def self.evaluate(rule : Rule, now : Int64) : Findings
        case rule.key
        when "host_disk"          then host_disk(rule)
        when "host_ram"           then host_ram(rule, now)
        when "smart_failure"      then smart_failure(now)
        when "vm_stopped"         then vm_stopped(rule, now)
        when "agent_unresponsive" then agent_unresponsive(rule, now)
        when "check_failing"      then check_failing(rule)
        when "ip_pool_low"        then ip_pool_low(rule)
        when "libvirtd_down"      then libvirtd_down
        when "mdraid_degraded"    then mdraid_degraded
        when "host_offline"       then host_offline(rule, now)
        else                           Findings.new(Set(Int64).new)
        end
      end

      def self.reconcile(rule_key : String, findings : Findings) : Nil
        findings.bad.each { |subject, (message, host_id)| Alerts.fire(rule_key, subject, message, host_id) }
        scope = findings.scope
        Alerts.firing_for(rule_key).each do |alert|
          next if findings.bad.has_key?(alert.subject) || findings.hold.includes?(alert.subject)
          host_id = alert.host_id
          next if scope && host_id && !scope.includes?(host_id)
          Alerts.resolve(rule_key, alert.subject)
        end
      end

      def self.observed(now : Int64) : Array(Observed)
        Hosts.all.compact_map do |host|
          latest = Monitoring.store.latest_host(host.id)
          next unless latest && now - latest.received_at <= FRESH_SECONDS
          Observed.new(host, latest.stats)
        end
      end

      def self.scope_of(observed : Array(Observed)) : Set(Int64)
        observed.map(&.host.id).to_set
      end

      def self.host_disk(rule : Rule) : Findings
        threshold = rule.threshold || DEFAULT_DISK_PERCENT
        seen = observed(Monitoring.now_unix)
        findings = Findings.new(scope_of(seen))
        seen.each do |entry|
          entry.stats.disks.each do |disk|
            next unless disk.percent > threshold
            findings.add("host:#{entry.host.name}:#{disk.mount}", "#{disk.mount} on #{entry.host.name} is #{Monitoring.number_text(disk.percent)}% full (limit #{Monitoring.number_text(threshold)}%)", entry.host.id)
          end
        end
        findings
      end

      def self.host_ram(rule : Rule, now : Int64) : Findings
        threshold = rule.threshold || DEFAULT_RAM_PERCENT
        duration = rule.duration_seconds.to_i64
        seen = observed(now)
        findings = Findings.new(scope_of(seen))
        seen.each do |entry|
          subject = "host:#{entry.host.name}"
          current = entry.stats.memory_percent
          next unless current > threshold
          findings.keep(subject)
          points = Monitoring.store.window(entry.host.id, "host", "mem", now - duration)
          sustained = duration == 0 || (!points.empty? && points.first[0] <= now - duration + SAMPLE_SLOP && points.all? { |(_, value)| value > threshold })
          next unless sustained
          findings.add(subject, "RAM on #{entry.host.name} is #{Monitoring.number_text(current)}% used, over the #{Monitoring.number_text(threshold)}% limit#{duration == 0 ? "" : " for #{Monitoring.span_text(duration)}"}", entry.host.id)
        end
        findings
      end

      def self.smart_reports(host : Host, now : Int64) : Array(HostTypes::SmartReport)?
        cache = Monitoring.store.smart(host.id)
        return cache.reports if cache && cache.next_at > now
        fetched = Monitoring.with_timeout(SMART_TIMEOUT) { host.smart }
        if fetched
          Monitoring.store.store_smart(host.id, Store::SmartCache.new(fetched, now + SMART_REFRESH))
          fetched
        else
          Monitoring.store.store_smart(host.id, Store::SmartCache.new(cache.try(&.reports), now + SMART_RETRY))
          cache.try(&.reports)
        end
      end

      def self.smart_failure(now : Int64) : Findings
        scope = Set(Int64).new
        findings = Findings.new(scope)
        Hosts.all.each do |host|
          next unless host.online?
          reports = smart_reports(host, now)
          next unless reports
          scope << host.id
          reports.reject(&.healthy).each do |report|
            findings.add("host:#{host.name}:#{report.device}", "#{report.device} is failing SMART: #{report.summary}", host.id)
          end
        end
        findings
      end

      def self.vm_rows(where : String) : Array({Int64, String})
        Hotdish.db.reader.query_all("SELECT host_id, name FROM vms WHERE #{where}") { |rs| {rs.read(Int64), rs.read(String)} }
      end

      def self.vm_stopped(rule : Rule, now : Int64) : Findings
        seen = observed(now)
        scope = scope_of(seen)
        findings = Findings.new(scope)
        vm_rows("desired_state = 'running' AND status = 'ready'").each do |(host_id, name)|
          next unless scope.includes?(host_id)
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

      def self.agent_unresponsive(rule : Rule, now : Int64) : Findings
        seen = observed(now)
        scope = scope_of(seen)
        findings = Findings.new(scope)
        vm_rows("status = 'ready'").each do |(host_id, name)|
          next unless scope.includes?(host_id)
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

      def self.check_failing(rule : Rule) : Findings
        threshold = (rule.threshold || DEFAULT_CHECK_RUNS).to_i
        findings = Findings.new
        Checks.all.each do |check|
          next unless check.enabled && check.consecutive_failures >= threshold
          findings.add("check:#{check.id}", "The #{check.kind.upcase} check on #{check.vm_name} (#{check.target}) has failed #{check.consecutive_failures} times in a row: #{check.last_error || "no error text"}", check.host_id)
        end
        findings
      end

      def self.ip_pool_low(rule : Rule) : Findings
        threshold = rule.threshold || DEFAULT_POOL_FREE
        scope = Set(Int64).new
        findings = Findings.new(scope)
        rows = Hotdish.db.reader.query_all("SELECT DISTINCT h.id, h.name FROM subnets s JOIN hosts h ON h.id = s.host_id") { |rs| {rs.read(Int64), rs.read(String)} }
        rows.each do |(host_id, host_name)|
          free = VMs::IpPool.free_count(host_id)
          scope << host_id
          next unless free < threshold
          findings.add("host:#{host_name}", "The IP pool on #{host_name} has only #{free} free address#{free == 1 ? "" : "es"} left (limit #{Monitoring.number_text(threshold)})", host_id)
        rescue error
          Log.warn(exception: error) { "couldn't count free addresses on host #{host_id}" }
        end
        findings
      end

      def self.libvirtd_down : Findings
        seen = observed(Monitoring.now_unix)
        findings = Findings.new(scope_of(seen))
        seen.each do |entry|
          findings.add("host:#{entry.host.name}", "libvirtd isn't running on #{entry.host.name}", entry.host.id) unless entry.stats.libvirtd_up
        end
        findings
      end

      def self.mdraid_degraded : Findings
        seen = observed(Monitoring.now_unix)
        findings = Findings.new(scope_of(seen))
        seen.each do |entry|
          entry.stats.raid.each do |array|
            findings.add("host:#{entry.host.name}:#{array.name}", "#{array.name} is degraded (#{array.state})", entry.host.id) if array.degraded
          end
        end
        findings
      end

      def self.host_offline(rule : Rule, now : Int64) : Findings
        limit = (rule.threshold || DEFAULT_OFFLINE).to_i64
        findings = Findings.new
        rows = Hotdish.db.reader.query_all("SELECT id, name, last_seen_at FROM hosts WHERE kind = 'remote' AND last_seen_at IS NOT NULL") { |rs| {rs.read(Int64), rs.read(String), rs.read(Int64)} }
        rows.each do |(id, name, last_seen)|
          silent = now - last_seen
          findings.add("host:#{name}", "no heartbeat from #{name} for #{Monitoring.span_text(silent)}", id) if silent > limit
        end
        findings
      end
    end
  end
end
