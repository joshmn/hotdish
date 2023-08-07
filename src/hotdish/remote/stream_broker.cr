require "./remote"
require "./transport"

module Hotdish
  module Remote
    module StreamBroker
      TTL = 30

      record Pending, host_id : Int64, channel : Channel(WebSocketIO), expires_at : Int64

      @@pending = {} of String => Pending
      @@mutex = Mutex.new

      def self.expect(host_id : Int64) : {String, Channel(WebSocketIO)}
        token = Random::Secure.hex(24)
        channel = Channel(WebSocketIO).new(1)
        @@mutex.synchronize do
          prune
          @@pending[token] = Pending.new(host_id, channel, Remote.now + TTL)
        end
        {token, channel}
      end

      def self.claim(token : String, host_id : Int64) : Channel(WebSocketIO)?
        @@mutex.synchronize do
          entry = @@pending[token]?
          return nil unless entry && entry.host_id == host_id && entry.expires_at >= Remote.now
          @@pending.delete(token)
          entry.channel
        end
      end

      def self.cancel(token : String) : Nil
        @@mutex.synchronize { @@pending.delete(token) }
      end

      def self.pending_count : Int32
        @@mutex.synchronize { @@pending.size }
      end

      def self.reset! : Nil
        @@mutex.synchronize { @@pending.clear }
      end

      private def self.prune : Nil
        now = Remote.now
        @@pending.reject! { |_token, entry| entry.expires_at < now }
      end
    end
  end
end
