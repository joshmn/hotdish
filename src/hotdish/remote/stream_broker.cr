require "./remote"
require "./transport"

module Hotdish
  module Remote
    class StreamBroker
      TTL = 30

      class Pending
        getter host_id : Int64
        getter channel : Channel(WebSocketIO)
        getter expires_at : Int64
        getter? abandoned : Bool = false

        def initialize(@host_id : Int64, @channel : Channel(WebSocketIO), @expires_at : Int64)
        end

        def abandon : Nil
          @abandoned = true
          select
          when io = @channel.receive
            io.close
          else
          end
        end

        def deliver(io : WebSocketIO) : Bool
          if abandoned?
            io.close
            return false
          end
          @channel.send(io)
          abandon if abandoned?
          true
        end
      end

      @pending = {} of String => Pending
      @open = {} of Int64 => Set(WebSocketIO)
      @mutex = Mutex.new

      def expect(host_id : Int64) : {String, Pending}
        token = Random::Secure.hex(24)
        entry = Pending.new(host_id, Channel(WebSocketIO).new(1), Remote.now + TTL)
        @mutex.synchronize do
          prune
          @pending[token] = entry
        end
        {token, entry}
      end

      def claim(token : String, host_id : Int64) : Pending?
        @mutex.synchronize do
          entry = @pending[token]?
          return nil unless entry && entry.host_id == host_id && entry.expires_at >= Remote.now
          @pending.delete(token)
          entry
        end
      end

      def cancel(token : String) : Nil
        entry = @mutex.synchronize { @pending.delete(token) }
        entry.try(&.abandon)
      end

      def track(host_id : Int64, io : WebSocketIO) : Nil
        @mutex.synchronize { (@open[host_id] ||= Set(WebSocketIO).new) << io }
      end

      def untrack(host_id : Int64, io : WebSocketIO) : Nil
        @mutex.synchronize { @open[host_id]?.try(&.delete(io)) }
      end

      def close_host(host_id : Int64) : Int32
        ios = @mutex.synchronize { (@open.delete(host_id) || Set(WebSocketIO).new).to_a }
        pending = @mutex.synchronize { @pending.select { |_token, entry| entry.host_id == host_id }.keys }
        pending.each { |token| cancel(token) }
        ios.each(&.close)
        ios.size
      end

      def open_count(host_id : Int64) : Int32
        @mutex.synchronize { @open[host_id]?.try(&.size) || 0 }
      end

      def pending_count : Int32
        @mutex.synchronize { @pending.size }
      end

      def reset! : Nil
        @mutex.synchronize do
          @pending.clear
          @open.clear
        end
      end

      private def prune : Nil
        now = Remote.now
        @pending.reject! { |_token, entry| entry.expires_at < now }
      end

      def self.expect(host_id : Int64) : {String, Pending}
        Hotdish.application.remote.streams.expect(host_id)
      end

      def self.claim(token : String, host_id : Int64) : Pending?
        Hotdish.application.remote.streams.claim(token, host_id)
      end

      def self.cancel(token : String) : Nil
        Hotdish.application.remote.streams.cancel(token)
      end

      def self.track(host_id : Int64, io : WebSocketIO) : Nil
        Hotdish.application.remote.streams.track(host_id, io)
      end

      def self.untrack(host_id : Int64, io : WebSocketIO) : Nil
        Hotdish.application.remote.streams.untrack(host_id, io)
      end

      def self.close_host(host_id : Int64) : Int32
        Hotdish.application.remote.streams.close_host(host_id)
      end

      def self.open_count(host_id : Int64) : Int32
        Hotdish.application.remote.streams.open_count(host_id)
      end

      def self.pending_count : Int32
        Hotdish.application.remote.streams.pending_count
      end

      def self.reset! : Nil
        Hotdish.application.remote.streams.reset!
      end
    end
  end
end
