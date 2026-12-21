require "./remote"
require "../backups/store"
require "../keys"

module Hotdish
  module Remote
    record AgentSchedule,
      vm_name : String,
      frequency : String,
      hour : Int32,
      weekday : Int32,
      keep_daily : Int32,
      keep_weekly : Int32,
      drill_interval_days : Int32,
      full_every_days : Int32 = 0,
      stream : Bool = false,
      destination_ids : Array(Int64) = [] of Int64 do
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
      heartbeat_seconds : Int32 = Checkins::HEARTBEAT_DEFAULT,
      sample_seconds : Int32 = Checkins::SAMPLE_DEFAULT,
      synced_at : Int64 = Remote.now,
      heavy_per_host : Int32 = Jobs::Slots::DEFAULT,
      destinations : Array(HostTypes::BackupTarget) = [] of HostTypes::BackupTarget do
      include JSON::Serializable

      def rule(key : String) : AgentRule?
        rules.find { |candidate| candidate.key == key && candidate.enabled }
      end

      def lowest_host_id : Int64?
        hosts.min_of?(&.id)
      end

      def heartbeat : Time::Span
        Checkins.clamp_heartbeat(heartbeat_seconds).seconds
      end

      def sample : Time::Span
        Checkins.clamp_sample(sample_seconds).seconds
      end
    end

    module ConfigBuilder
      CRITICAL_RULES = Set{"host_disk", "host_ram", "libvirtd_down", "mdraid_degraded", "panel_unreachable"}

      def self.build(host_id : Int64) : AgentConfig
        selected = rules
        notify = selected.any? { |rule| rule.enabled && CRITICAL_RULES.includes?(rule.key) }
        selected_channels = notify ? channels : [] of AgentChannel
        selected_smtp = selected_channels.any? { |channel| channel.kind == "email" } ? smtp : nil
        scheduled = schedules(host_id)
        ids = scheduled.flat_map(&.destination_ids).uniq!
        targets = ids.map { |id| Backups::Destinations.resolve(id, host_id) }
        legacy = targets.size == 1 && targets.first.legacy?
        if legacy
          scheduled = scheduled.map { |entry| entry.copy_with(destination_ids: [] of Int64) }
        end
        AgentConfig.new(
          scheduled, legacy ? targets.first.s3 : nil, scheduled.empty? ? "" : age_recipient, selected_channels, selected_smtp, deadman,
          selected, hosts, Settings.int("backup.window_start_hour"), Settings.int("backup.window_end_hour"),
          heartbeat_seconds: Checkins.heartbeat_seconds, sample_seconds: Checkins.sample_seconds, heavy_per_host: Jobs::Slots.limit, destinations: legacy ? [] of HostTypes::BackupTarget : targets)
      end

      def self.age_recipient : String
        Keys.age_recipient
      rescue error
        Log.error(exception: error) { "couldn't read the backup key, so hosts can't back up on their own while the panel is down" }
        ""
      end

      def self.host_s3(host_id : Int64) : {String?, String?, String?}
        Hotdish.db.reader.query_one?("SELECT s3_access_key, s3_secret_key, s3_prefix FROM hosts WHERE id = ?", host_id, as: {String?, String?, String?}) || {nil, nil, nil}
      end

      def self.host_s3_custom?(host_id : Int64) : Bool
        access, secret, _ = host_s3(host_id)
        !access.nil? && !secret.nil?
      end

      def self.schedules(host_id : Int64) : Array(AgentSchedule)
        rows = Hotdish.db.reader.query_all("SELECT id, name FROM vms WHERE host_id = ? ORDER BY name", host_id, as: {Int64, String})
        rows.compact_map do |(vm_id, name)|
          schedule = Backups::Store.schedule(vm_id)
          next if schedule.off?
          ids = Backups::Destinations.selected(vm_id)
          AgentSchedule.new(name, schedule.frequency, schedule.hour, schedule.weekday, schedule.keep_daily, schedule.keep_weekly, schedule.drill_interval_days, schedule.full_every, schedule.stream?, ids)
        end
      end

      def self.s3(host_id : Int64) : HostTypes::S3Target?
        bucket = Settings.string("s3.bucket")
        return nil if bucket.empty?
        custom_access, custom_secret, custom_prefix = host_s3(host_id)
        if custom_access && custom_secret
          access = Hotdish.secret_box.decrypt(custom_access)
          secret = Hotdish.secret_box.decrypt(custom_secret)
          prefix = custom_prefix.try(&.strip.presence) || Settings.string("s3.prefix")
        else
          access = Settings.secret("s3.access_key")
          secret = Settings.secret("s3.secret_key")
          prefix = Settings.string("s3.prefix")
        end
        return nil if access.nil? || secret.nil?
        HostTypes::S3Target.new(Settings.string("s3.endpoint"), Settings.string("s3.region"), bucket, prefix, access, secret, Settings.bool("s3.path_style"))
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
        AgentDeadMan.new("", Settings.int("deadman.interval_seconds"))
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
