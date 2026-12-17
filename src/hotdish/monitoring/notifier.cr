require "./monitoring"

module Hotdish
  module Monitoring
    module Notifier
      DELIVERY_TIMEOUT = 60.seconds

      record Delivery, channel : AlertChannel, ok : Bool, detail : String

      class_property sink : Proc(Notification, Nil) = ->(notification : Notification) { Notifier.default_sink(notification) }

      def self.pending?(alert_id : Int64) : Bool
        Monitoring.services.pending_notifications.includes?(alert_id)
      end

      def self.dispatch(notification : Notification) : Nil
        id = notification.alert_id
        Monitoring.services.pending_notifications << id if id && notification.kind != "resolved"
        sink.call(notification)
      end

      def self.finish(notification : Notification, delivered : Bool) : Nil
        id = notification.alert_id
        return unless id
        Monitoring.services.pending_notifications.delete(id)
        Alerts.mark_notified(id) if delivered && notification.kind.in?("firing", "reminder")
      end

      def self.default_sink(notification : Notification) : Nil
        spawn(name: "monitoring-notify") do
          delivered = false
          begin
            delivered = deliver(notification).any?(&.ok)
          rescue error
            Log.warn(exception: error) { "delivering an alert failed" }
          ensure
            finish(notification, delivered)
          end
        end
      end

      def self.targets : Array(AlertChannel)
        channels = AlertChannels.enabled
        if Mailer.configured? && !Mailer.recipients.empty? && AlertChannels.all.none?(&.email?)
          channels << AlertChannel.new(0_i64, "SMTP recipients", "email", "email", "", true, 0_i64)
        end
        channels
      end

      def self.deliver(notification : Notification) : Array(Delivery)
        channels = targets
        results = Channel(Delivery).new(channels.size)
        channels.each do |channel|
          spawn(name: "monitoring-notify-#{channel.id}") do
            results.send(deliver_one(channel, notification))
          end
        end
        channels.map { results.receive }
      end

      def self.deliver_one(channel : AlertChannel, notification : Notification) : Delivery
        detail = Monitoring.with_timeout(DELIVERY_TIMEOUT) { AlertChannels.transmit(channel, notification) }
        if detail
          Delivery.new(channel, true, detail)
        else
          Log.warn { "channel #{channel.id} (#{channel.name}) didn't take the alert" }
          Delivery.new(channel, false, "failed, or gave up after #{DELIVERY_TIMEOUT.total_seconds.to_i}s")
        end
      end

      def self.reset! : Nil
        Monitoring.services.pending_notifications.clear
        @@sink = ->(notification : Notification) { Notifier.default_sink(notification) }
      end
    end
  end
end
