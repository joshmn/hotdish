require "./monitoring"

module Hotdish
  module Monitoring
    module Notifier
      DELIVERY_TIMEOUT = 30.seconds

      record Delivery, channel : AlertChannel, ok : Bool, detail : String

      class_property sink : Proc(Notification, Nil) = ->(notification : Notification) { Notifier.default_sink(notification) }

      def self.default_sink(notification : Notification) : Nil
        spawn(name: "monitoring-notify") do
          deliver(notification)
        rescue error
          Log.warn(exception: error) { "delivering an alert failed" }
        end
      end

      def self.dispatch(notification : Notification) : Nil
        sink.call(notification)
      end

      def self.deliver(notification : Notification) : Array(Delivery)
        channels = AlertChannels.enabled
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
        @@sink = ->(notification : Notification) { Notifier.default_sink(notification) }
      end
    end
  end
end
