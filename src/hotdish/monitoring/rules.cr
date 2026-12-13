require "./monitoring"

module Hotdish
  module Monitoring
    record Rule, id : Int64, key : String, name : String, threshold : Float64?, duration_seconds : Int32, enabled : Bool do
      include JSON::Serializable

      COLUMNS = "id, key, name, threshold, duration_seconds, enabled"

      def self.from_rs(rs : DB::ResultSet) : Rule
        new(rs.read(Int64), rs.read(String), rs.read(String), rs.read(Float64?), rs.read(Int32), rs.read(Int64) == 1)
      end
    end

    module Rules
      DURATION_KEYS = Set{"host_ram", "vm_stopped", "agent_unresponsive"}
      DURATION_MAX  = {"host_ram" => 3600}

      UNITS = {
        "host_disk"         => "percent",
        "vm_disk"           => "percent",
        "host_ram"          => "percent",
        "check_failing"     => "failures",
        "backup_overdue"    => "hours",
        "ip_pool_low"       => "free addresses",
        "drill_overdue"     => "days",
        "panel_unreachable" => "hours",
        "host_offline"      => "seconds",
      }

      def self.all : Array(Rule)
        Hotdish.db.reader.query_all("SELECT #{Rule::COLUMNS} FROM alert_rules ORDER BY id") { |rs| Rule.from_rs(rs) }
      end

      def self.find(key : String) : Rule?
        Hotdish.db.reader.query_one?("SELECT #{Rule::COLUMNS} FROM alert_rules WHERE key = ?", key) { |rs| Rule.from_rs(rs) }
      end

      def self.enabled?(key : String) : Bool
        find(key).try(&.enabled) != false
      end

      def self.name_for(key : String) : String
        find(key).try(&.name) || key
      end

      def self.has_threshold?(rule : Rule) : Bool
        UNITS.has_key?(rule.key)
      end

      def self.has_duration?(rule : Rule) : Bool
        DURATION_KEYS.includes?(rule.key)
      end

      def self.update(key : String, threshold : Float64?, duration_seconds : Int32?, enabled : Bool, actor : Audit::Actor) : Rule
        save([checked(key, threshold, duration_seconds, enabled)], actor)
        find(key).not_nil!
      end

      def self.checked(key : String, threshold : Float64?, duration_seconds : Int32?, enabled : Bool) : Rule
        rule = find(key) || raise ValidationError.new("there's no alert rule called #{key}")
        threshold = rule.threshold if threshold.nil? || !has_threshold?(rule)
        duration = duration_seconds || rule.duration_seconds
        raise ValidationError.new("the threshold can't be negative") if threshold && threshold < 0
        raise ValidationError.new("the duration can't be negative") if duration < 0
        limit = DURATION_MAX[key]?
        raise ValidationError.new("the duration can't be more than #{limit} seconds, because Hot Dish only keeps an hour of history") if limit && duration > limit
        if key == "host_offline" && threshold && threshold != rule.threshold
          least = Checkins.least_offline_seconds
          raise ValidationError.new("#{rule.name}: has to be at least #{least} seconds, 3 times how often hosts check in (every #{Checkins.heartbeat_seconds} seconds). To go lower, make hosts check in more often under System, Defaults, Check-ins.") if threshold < least
        end
        rule.copy_with(threshold: threshold, duration_seconds: duration, enabled: enabled)
      end

      def self.save(rules : Array(Rule), actor : Audit::Actor) : Nil
        Hotdish.db.transaction do |conn|
          rules.each do |rule|
            conn.exec(<<-SQL, rule.threshold, rule.duration_seconds, rule.enabled ? 1 : 0, rule.key)
              UPDATE alert_rules SET threshold = ?, duration_seconds = ?, enabled = ?, updated_at = unixepoch() WHERE key = ?
              SQL
          end
        end
        rules.each do |rule|
          Audit.record("alert_rule.update", actor, target: "rule:#{rule.key}", details: {
            "threshold"        => rule.threshold.try { |value| Monitoring.number_text(value) } || "",
            "duration_seconds" => rule.duration_seconds.to_s,
            "enabled"          => rule.enabled.to_s,
          })
        end
      end
    end
  end
end
