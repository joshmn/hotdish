require "./remote"

module Hotdish
  module Remote
    record AgentSchedule,
      vm_name : String,
      frequency : String,
      hour : Int32,
      weekday : Int32,
      keep_daily : Int32,
      keep_weekly : Int32,
      drill_interval_days : Int32 do
      include JSON::Serializable
    end

    record AgentChannel, name : String, kind : String, format : String, target : String do
      include JSON::Serializable
    end

    record AgentSmtp,
      host : String,
      port : Int32,
      tls : String,
      username : String,
      password : String,
      from : String,
      recipients : Array(String) do
      include JSON::Serializable
    end

    record AgentDeadMan, url : String, interval_seconds : Int32 do
      include JSON::Serializable
    end

    record AgentRule, key : String, threshold : Float64?, duration_seconds : Int32, enabled : Bool do
      include JSON::Serializable
    end

    record AgentHostRef, id : Int64, name : String do
      include JSON::Serializable
    end

    record AgentConfig,
      schedules : Array(AgentSchedule),
      s3 : HostTypes::S3Target?,
      age_recipient : String,
      channels : Array(AgentChannel),
      smtp : AgentSmtp?,
      deadman : AgentDeadMan?,
      rules : Array(AgentRule),
      hosts : Array(AgentHostRef),
      window_start_hour : Int32,
      window_end_hour : Int32,
      synced_at : Int64 = Remote.now do
      include JSON::Serializable

      def rule(key : String) : AgentRule?
        rules.find { |candidate| candidate.key == key && candidate.enabled }
      end

      def lowest_host_id : Int64?
        hosts.min_of?(&.id)
      end
    end

    module ConfigBuilder
      def self.build(host_id : Int64) : AgentConfig
        AgentConfig.new(
          schedules(host_id), s3, Settings.string("backup.age_public_key"), channels, smtp, deadman,
          rules, hosts, Settings.int("backup.window_start_hour"), Settings.int("backup.window_end_hour"))
      end

      def self.schedules(host_id : Int64) : Array(AgentSchedule)
        Hotdish.db.reader.query_all(<<-SQL, host_id) { |rs| AgentSchedule.new(rs.read(String), rs.read(String), rs.read(Int32), rs.read(Int32), rs.read(Int32), rs.read(Int32), rs.read(Int32)) }
          SELECT vms.name, s.frequency, s.hour, s.weekday, s.keep_daily, s.keep_weekly, s.drill_interval_days
          FROM backup_schedules s JOIN vms ON vms.id = s.vm_id
          WHERE vms.host_id = ? AND s.frequency != 'off' ORDER BY vms.name
          SQL
      end

      def self.s3 : HostTypes::S3Target?
        bucket = Settings.string("s3.bucket")
        access = Settings.secret("s3.access_key")
        secret = Settings.secret("s3.secret_key")
        return nil if bucket.empty? || access.nil? || secret.nil?
        HostTypes::S3Target.new(Settings.string("s3.endpoint"), Settings.string("s3.region"), bucket, Settings.string("s3.prefix"), access, secret, Settings.bool("s3.path_style"))
      end

      def self.channels : Array(AgentChannel)
        Hotdish.db.reader.query_all("SELECT name, kind, format, target FROM alert_channels WHERE enabled = 1 ORDER BY id") { |rs| AgentChannel.new(rs.read(String), rs.read(String), rs.read(String), rs.read(String)) }
      end

      def self.smtp : AgentSmtp?
        host = Settings.string("smtp.host").strip
        from = Settings.string("smtp.from").strip
        return nil if host.empty? || from.empty?
        AgentSmtp.new(host, Settings.int("smtp.port"), Settings.string("smtp.tls"), Settings.string("smtp.username"), Settings.secret("smtp.password") || "", from, Settings.list("smtp.recipients"))
      end

      def self.deadman : AgentDeadMan?
        url = Settings.string("deadman.url").strip
        return nil if url.empty?
        AgentDeadMan.new(url, Settings.int("deadman.interval_seconds"))
      end

      def self.rules : Array(AgentRule)
        Hotdish.db.reader.query_all("SELECT key, threshold, duration_seconds, enabled FROM alert_rules WHERE key IN ('host_disk', 'host_ram', 'libvirtd_down', 'mdraid_degraded', 'panel_unreachable')") do |rs|
          AgentRule.new(rs.read(String), rs.read(Float64?), rs.read(Int32), rs.read(Int64) == 1)
        end
      end

      def self.hosts : Array(AgentHostRef)
        Hotdish.db.reader.query_all("SELECT id, name FROM hosts WHERE kind = 'remote' ORDER BY id") { |rs| AgentHostRef.new(rs.read(Int64), rs.read(String)) }
      end
    end
  end
end
