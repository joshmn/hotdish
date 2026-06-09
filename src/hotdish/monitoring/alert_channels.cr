require "./monitoring"

module Hotdish
  module Monitoring
    record AlertChannel, id : Int64, name : String, kind : String, format : String, target : String, enabled : Bool, created_at : Int64 do
      include JSON::Serializable

      COLUMNS = "id, name, kind, format, target, enabled, created_at"

      def self.from_rs(rs : DB::ResultSet) : AlertChannel
        new(rs.read(Int64), rs.read(String), rs.read(String), rs.read(String), rs.read(String), rs.read(Int64) == 1, rs.read(Int64))
      end

      def email? : Bool
        kind == "email"
      end

      def recipients : Array(String)
        target.split(/[\s,;]+/).reject(&.empty?)
      end

      def type_label : String
        case format
        when "email"   then "Email"
        when "slack"   then "Slack"
        when "discord" then "Discord"
        when "ntfy"    then "ntfy"
        else                "Generic JSON"
        end
      end
    end

    module AlertChannels
      TYPES = %w(email slack discord ntfy generic)

      EMAIL_PATTERN = /\A[^@\s]+@[^@\s]+\.[^@\s]+\z/

      def self.all : Array(AlertChannel)
        Hotdish.db.reader.query_all("SELECT #{AlertChannel::COLUMNS} FROM alert_channels ORDER BY id") { |rs| AlertChannel.from_rs(rs) }
      end

      def self.enabled : Array(AlertChannel)
        all.select(&.enabled)
      end

      def self.find(id : Int64) : AlertChannel?
        Hotdish.db.reader.query_one?("SELECT #{AlertChannel::COLUMNS} FROM alert_channels WHERE id = ?", id) { |rs| AlertChannel.from_rs(rs) }
      end

      def self.create(name : String, type : String, target : String, actor : Audit::Actor) : AlertChannel
        name = name.strip
        target = target.strip
        raise ValidationError.new("the channel needs a name") if name.empty?
        raise ValidationError.new("pick a channel type: email, Slack, Discord, ntfy or generic JSON") unless TYPES.includes?(type)
        kind = type == "email" ? "email" : "webhook"
        if kind == "email"
          recipients = target.split(/[\s,;]+/).reject(&.empty?)
          raise ValidationError.new("#{recipients.find { |entry| !entry.matches?(EMAIL_PATTERN) }} isn't an email address") if recipients.any? { |entry| !entry.matches?(EMAIL_PATTERN) }
          target = recipients.join(", ")
        else
          raise ValidationError.new("the webhook URL has to start with http:// or https://") unless Webhook.valid_url?(target)
        end
        id = Hotdish.db.writer.exec("INSERT INTO alert_channels (name, kind, format, target) VALUES (?, ?, ?, ?)", name, kind, type, target).last_insert_id
        Audit.record("alert_channel.create", actor, target: "channel:#{id}", details: {"name" => name, "type" => type})
        find(id).not_nil!
      end

      def self.set_enabled(id : Int64, enabled : Bool, actor : Audit::Actor) : Bool
        changed = Hotdish.db.writer.exec("UPDATE alert_channels SET enabled = ? WHERE id = ?", enabled ? 1 : 0, id).rows_affected > 0
        Audit.record("alert_channel.#{enabled ? "enable" : "disable"}", actor, target: "channel:#{id}") if changed
        changed
      end

      def self.delete(id : Int64, actor : Audit::Actor) : Bool
        channel = find(id)
        return false unless channel
        Hotdish.db.writer.exec("DELETE FROM alert_channels WHERE id = ?", id)
        Audit.record("alert_channel.delete", actor, target: "channel:#{id}", details: {"name" => channel.name})
        true
      end

      def self.transmit(channel : AlertChannel, notification : Notification) : String
        if channel.email?
          recipients = channel.recipients
          recipients = nil if recipients.empty?
          Mailer.deliver(notification.headline, notification.body, recipients)
        else
          "Webhook answered #{Webhook.deliver(channel.format, channel.target, notification)}."
        end
      end

      def self.test(id : Int64, actor : Audit::Actor) : String
        channel = find(id) || raise ValidationError.new("that channel doesn't exist")
        result = transmit(channel, Notification.sample)
        Audit.record("alert_channel.test", actor, target: "channel:#{id}", details: {"name" => channel.name})
        result
      rescue error : Mailer::Error | Webhook::Error
        Audit.record("alert_channel.test", actor, target: "channel:#{id}", details: {"error" => error.message.to_s}, result: Audit::Result::Failed)
        raise error
      end
    end
  end
end
