require "./monitoring"

module Hotdish
  module Monitoring
    module Engine
      LOCAL_RULES = %w(host_disk vm_disk host_ram smart_failure vm_stopped agent_unresponsive check_failing ip_pool_low libvirtd_down mdraid_degraded host_offline vm_crashed)

      FRESH_SECONDS        =   30_i64
      SAMPLE_SLOP          =    4_i64
      SMART_REFRESH        = 3600_i64
      SMART_RETRY          =  300_i64
      SMART_TIMEOUT        = 30.seconds
      PERCENT_BAND         =     2.0
      DEFAULT_DISK_PERCENT =    85.0
      DEFAULT_VM_DISK      =    90.0
      GUEST_DISK_FRESH     = 300_i64
      DEFAULT_RAM_PERCENT  =    90.0
      DEFAULT_CHECK_RUNS   =     3.0
      DEFAULT_POOL_FREE    =     2.0
      DEFAULT_OFFLINE      = Checkins::OFFLINE_DEFAULT.to_f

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

      class_property clear_after : Int32 = 3

      @@streaks = Hash({String, String}, Int32).new

      def self.reset! : Nil
        @@streaks.clear
        @@clear_after = 3
      end

      record Observed, host : Host, stats : HostTypes::HostStats

      def self.run_loops : Nil
        Runtime.every(30.seconds, "monitoring-alerts") { tick }
        Runtime.every(60.seconds, "monitoring-smart") { refresh_smart_everywhere }
      end

      def self.tick : Nil
        run
        Alerts.renotify
      end

      def self.run : Nil
        now = Monitoring.now_unix
        Rules.all.each do |rule|
          begin
            if !rule.enabled
              Alerts.firing_for(rule.key).each do |alert|
                @@streaks.delete({rule.key, alert.subject})
                Alerts.resolve(rule.key, alert.subject)
              end
            elsif LOCAL_RULES.includes?(rule.key)
              reconcile(rule.key, evaluate(rule, now))
            end
          rescue error
            Log.warn(exception: error) { "couldn't evaluate rule #{rule.key}" }
          end
        end
      end

      def self.evaluate(rule : Rule, now : Int64) : Findings
        case rule.key
        when "host_disk", "vm_disk" then disk(rule, now)
        when "host_ram"             then host_ram(rule, now)
        when "smart_failure"        then smart_failure(now)
        when "vm_stopped"           then vm_stopped(rule, now)
        when "agent_unresponsive"   then agent_unresponsive(rule, now)
        when "check_failing"        then check_failing(rule)
        when "ip_pool_low"          then ip_pool_low(rule)
        when "libvirtd_down"        then libvirtd_down(now)
        when "mdraid_degraded"      then mdraid_degraded(now)
        when "host_offline"         then host_offline(rule, now)
        when "vm_crashed"           then Crashes.findings(now)
        else                             Findings.new(Set(Int64).new)
        end
      end

      def self.reconcile(rule_key : String, findings : Findings) : Nil
        findings.bad.each do |subject, (message, host_id)|
          @@streaks.delete({rule_key, subject})
          Alerts.fire(rule_key, subject, message, host_id)
        end
        scope = findings.scope
        Alerts.firing_for(rule_key).each do |alert|
          streak_key = {rule_key, alert.subject}
          next if findings.bad.has_key?(alert.subject)
          if findings.hold.includes?(alert.subject)
            @@streaks.delete(streak_key)
            next
          end
          host_id = alert.host_id
          next if scope && host_id && !scope.includes?(host_id)
          streak = (@@streaks[streak_key]? || 0) + 1
          if streak >= clear_after
            @@streaks.delete(streak_key)
            Alerts.resolve(rule_key, alert.subject)
          else
            @@streaks[streak_key] = streak
          end
        end
      end

      def self.fresh_seconds : Int64
        {FRESH_SECONDS, Checkins.sample_seconds.to_i64 * 3}.max
      end

      def self.sample_slop : Int64
        {SAMPLE_SLOP, Checkins.sample_seconds.to_i64 + 2}.max
      end

      def self.observed(now : Int64) : Array(Observed)
        fresh = fresh_seconds
        Hosts.all.compact_map do |host|
          latest = Monitoring.store.latest_host(host.id)
          next unless latest && now - latest.received_at <= fresh
          Observed.new(host, latest.stats)
        end
      end

      def self.scope_of(observed : Array(Observed)) : Set(Int64)
        observed.map(&.host.id).to_set
      end

      def self.host_disk(rule : Rule, now : Int64) : Findings
        threshold = rule.threshold || DEFAULT_DISK_PERCENT
        seen = observed(now)
        findings = Findings.new(scope_of(seen))
        seen.each do |entry|
          entry.stats.disks.each do |disk|
            findings.keep("host:#{entry.host.name}:#{disk.mount}") if disk.percent > threshold - PERCENT_BAND
            next unless disk.percent > threshold
            findings.add("host:#{entry.host.name}:#{disk.mount}", "#{disk.mount} on #{entry.host.name} is #{Monitoring.number_text(disk.percent)}% full (limit #{Monitoring.number_text(threshold)}%)", entry.host.id)
          end
        end
        findings
      end

      def self.disk(rule : Rule, now : Int64) : Findings
        rule.key == "vm_disk" ? vm_disk(rule, now) : host_disk(rule, now)
      end

      def self.vm_disk(rule : Rule, now : Int64) : Findings
        threshold = rule.threshold || DEFAULT_VM_DISK
        scope = scope_of(observed(now))
        findings = Findings.new(scope)
        vm_rows("status = 'ready' AND #{NOT_MOVING}").each do |(host_id, name)|
          next unless scope.includes?(host_id)
          disks = Monitoring.store.guest_disks(host_id, name) || next
          filesystems = disks.filesystems || next
          fresh = now - disks.at <= GUEST_DISK_FRESH
          filesystems.each { |filesystem| judge_vm_disk(findings, host_id, name, filesystem, threshold, fresh) }
        end
        findings
      end

      def self.judge_vm_disk(findings : Findings, host_id : Int64, name : String, filesystem : HostTypes::GuestFilesystem, threshold : Float64, fresh : Bool) : Nil
        subject = "vm:#{name}:#{filesystem.mount}"
        findings.keep(subject) if !fresh || filesystem.percent > threshold - PERCENT_BAND
        return unless fresh && filesystem.percent > threshold
        left = Monitoring.bytes_text(filesystem.total_bytes - filesystem.used_bytes)
        findings.add(subject, "#{filesystem.mount} inside #{name} is #{Monitoring.number_text(filesystem.percent)}% full, #{left} left (limit #{Monitoring.number_text(threshold)}%)", host_id)
      end

      def self.host_ram(rule : Rule, now : Int64) : Findings
        threshold = rule.threshold || DEFAULT_RAM_PERCENT
        duration = rule.duration_seconds.to_i64
        slop = sample_slop
        seen = observed(now)
        findings = Findings.new(scope_of(seen))
        seen.each do |entry|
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

      def self.refresh_smart_everywhere : Nil
        Hosts.all.each do |host|
          spawn(name: "monitoring-smart-#{host.id}") do
            refresh_smart(host)
          rescue error
            Log.warn(exception: error) { "couldn't refresh smart data on host #{host.id}" }
          end
        end
      end

      def self.refresh_smart(host : Host, now : Int64 = Monitoring.now_unix) : Nil
        return unless host.online?
        cache = Monitoring.store.smart(host.id)
        return if cache && cache.next_at > now
        fetched = Monitoring.with_timeout(SMART_TIMEOUT, "smart:#{host.id}") { host.smart }
        if fetched
          Monitoring.store.store_smart(host.id, Store::SmartCache.new(fetched, now + SMART_REFRESH))
        else
          Monitoring.store.store_smart(host.id, Store::SmartCache.new(cache.try(&.reports), now + SMART_RETRY))
        end
      end

      def self.smart_failure(now : Int64) : Findings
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

      NOT_MOVING = "id NOT IN (SELECT vm_id FROM vm_moves WHERE state IN ('running', 'switched'))"
      NOT_RESCUE = "id NOT IN (SELECT vm_id FROM vm_rescues)"

      def self.vm_rows(where : String) : Array({Int64, String})
        Hotdish.db.reader.query_all("SELECT host_id, name FROM vms WHERE #{where}") { |rs| {rs.read(Int64), rs.read(String)} }
      end

      def self.vm_stopped(rule : Rule, now : Int64) : Findings
        seen = observed(now)
        scope = scope_of(seen)
        findings = Findings.new(scope)
        vm_rows("desired_state = 'running' AND status = 'ready' AND #{NOT_MOVING} AND #{NOT_RESCUE}").each do |(host_id, name)|
          next unless scope.includes?(host_id)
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

      def self.agent_unresponsive(rule : Rule, now : Int64) : Findings
        seen = observed(now)
        scope = scope_of(seen)
        findings = Findings.new(scope)
        vm_rows("status = 'ready' AND #{NOT_MOVING} AND #{NOT_RESCUE} AND id NOT IN (SELECT vm_id FROM vm_iso_installs WHERE agent_seen_at IS NULL)").each do |(host_id, name)|
          next unless scope.includes?(host_id)
          vm_state = Monitoring.store.vm_state(host_id, name)
          agent = Monitoring.store.agent_state(host_id, name)
          if agent.nil?
            findings.keep("vm:#{name}") unless vm_state && !vm_state.up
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

      def self.libvirtd_down(now : Int64) : Findings
        seen = observed(now)
        findings = Findings.new(scope_of(seen))
        seen.each do |entry|
          findings.add("host:#{entry.host.name}", "libvirtd isn't running on #{entry.host.name}", entry.host.id) unless entry.stats.libvirtd_up
        end
        findings
      end

      def self.mdraid_degraded(now : Int64) : Findings
        seen = observed(now)
        findings = Findings.new(scope_of(seen))
        seen.each do |entry|
          entry.stats.raid.each do |array|
            findings.add("host:#{entry.host.name}:#{array.name}", "RAID array #{array.name} on #{entry.host.name} is degraded (#{array.state})", entry.host.id) if array.degraded
          end
        end
        findings
      end

      def self.host_offline(rule : Rule, now : Int64) : Findings
        findings = Findings.new
        quiet_hosts(now, offline_limit(rule)).each do |(id, name, silent)|
          findings.add("host:#{name}", "#{name} hasn't checked in for #{Monitoring.span_text(silent)}", id)
        end
        findings
      end

      def self.offline_limit(rule : Rule? = Rules.find("host_offline")) : Int64
        (rule.try(&.threshold) || DEFAULT_OFFLINE).to_i64
      end

      def self.quiet_hosts(now : Int64, limit : Int64 = offline_limit) : Array({Int64, String, Int64})
        rows = Hotdish.db.reader.query_all("SELECT id, name, last_seen_at FROM hosts WHERE kind = 'remote' AND last_seen_at IS NOT NULL ORDER BY id") { |rs| {rs.read(Int64), rs.read(String), rs.read(Int64)} }
        rows.compact_map do |(id, name, last_seen)|
          silent = now - last_seen
          {id, name, silent} if silent > limit
        end
      end
    end
  end
end
