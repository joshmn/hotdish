require "json"

module Hotdish
  module Events
    class Subscription
      getter topics = Set(String).new
      getter channel = Channel(String).new(512)

      def deliver(message : String) : Nil
        select
        when channel.send(message)
        else
        end
      end

      def close : Nil
        channel.close
      end
    end

    class Hub
      @subscriptions = Set(Subscription).new
      @mutex = Mutex.new

      def subscribe : Subscription
        subscription = Subscription.new
        @mutex.synchronize { @subscriptions << subscription }
        subscription
      end

      def listen(subscription : Subscription, topic : String) : Nil
        @mutex.synchronize { subscription.topics << topic }
      end

      def ignore(subscription : Subscription, topic : String) : Nil
        @mutex.synchronize { subscription.topics.delete(topic) }
      end

      def unsubscribe(subscription : Subscription) : Nil
        @mutex.synchronize { @subscriptions.delete(subscription) }
        subscription.close
      end

      def publish(topic : String, type : String, data) : Nil
        message = {topic: topic, type: type, data: data}.to_json
        targets = @mutex.synchronize { @subscriptions.select(&.topics.includes?(topic)) }
        targets.each(&.deliver(message))
      end

      def subscriber_count(topic : String) : Int32
        @mutex.synchronize { @subscriptions.count(&.topics.includes?(topic)) }
      end
    end

    class_getter hub = Hub.new

    def self.publish(topic : String, type : String, data) : Nil
      hub.publish(topic, type, data)
    end
  end
end
