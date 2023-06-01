require "json"
require "../events"
require "../runtime"
require "./realtime"

module Hotdish
  module Realtime
    class ConsoleTail
      BACKLOG_BYTES = 64 * 1024

      alias Reader = Proc(Int64, {String, Int64})

      getter name : String
      getter offset : Int64 = 0_i64
      getter backlog : String = ""
      property holders : Int32 = 0

      @subscriptions = Set(Events::Subscription).new
      @generation = 0
      @running = false
      @primed = false
      @failing = false

      def initialize(@name : String, @reader : Reader, @hub : Events::Hub = Events.hub, @interval : Time::Span = 500.milliseconds)
        @mutex = Mutex.new
      end

      def topic : String
        "console:#{@name}"
      end

      def attach(subscription : Events::Subscription) : Nil
        @mutex.synchronize do
          prime unless @primed
          subscription.deliver(message(@backlog)) unless @backlog.empty?
          @hub.listen(subscription, topic)
          @subscriptions << subscription
          start unless @running
        end
      end

      def detach(subscription : Events::Subscription) : Bool
        @mutex.synchronize do
          @hub.ignore(subscription, topic)
          @subscriptions.delete(subscription)
        end
      end

      def subscriber_count : Int32
        @mutex.synchronize { @subscriptions.size }
      end

      def running? : Bool
        @running
      end

      def stop : Nil
        @mutex.synchronize do
          @running = false
          @generation += 1
        end
      end

      def poll_once : Nil
        text, next_offset = @reader.call(@offset)
        @mutex.synchronize do
          @offset = next_offset
          next if text.empty?
          @backlog = trim(@backlog + text)
          @hub.publish(topic, "chunk", {text: text})
        end
      end

      private def prime : Nil
        text, next_offset = @reader.call(-BACKLOG_BYTES.to_i64)
        @offset = next_offset
        @backlog = trim(text)
        @primed = true
      end

      private def start : Nil
        @running = true
        @generation += 1
        generation = @generation
        spawn(name: "console-tail-#{@name}") do
          until stale?(generation)
            begin
              poll_once
              recovered if @failing
            rescue error
              failed(error)
            end
            sleep @interval
          end
        end
      end

      private def stale?(generation : Int32) : Bool
        Runtime.stopping? || @mutex.synchronize { generation != @generation || !@running }
      end

      private def recovered : Nil
        @failing = false
        Log.info { "reading the console of #{@name} works again" }
      end

      private def failed(error : Exception) : Nil
        return if @failing
        @failing = true
        Log.warn { "couldn't read the console of #{@name}: #{error.message}" }
      end

      private def message(text : String) : String
        {topic: topic, type: "chunk", data: {text: text}}.to_json
      end

      private def trim(text : String) : String
        return text if text.bytesize <= BACKLOG_BYTES
        bytes = text.to_slice[text.bytesize - BACKLOG_BYTES, BACKLOG_BYTES]
        skip = 0
        while skip < bytes.size && (bytes[skip] & 0xC0_u8) == 0x80_u8
          skip += 1
        end
        String.new(bytes[skip, bytes.size - skip])
      end
    end

    class ConsoleTails
      alias Resolver = Proc(String, ConsoleTail::Reader)

      def initialize(@resolver : Resolver, @hub : Events::Hub = Events.hub, @interval : Time::Span = 500.milliseconds)
        @tails = {} of String => ConsoleTail
        @mutex = Mutex.new
      end

      def attach(name : String, subscription : Events::Subscription) : Nil
        tail = @mutex.synchronize do
          existing = @tails[name]?
          unless existing
            existing = ConsoleTail.new(name, @resolver.call(name), @hub, @interval)
            @tails[name] = existing
          end
          existing.holders += 1
          existing
        end
        begin
          tail.attach(subscription)
        rescue error
          release(tail)
          raise error
        end
      end

      def detach(name : String, subscription : Events::Subscription) : Nil
        tail = @mutex.synchronize { @tails[name]? }
        return unless tail
        release(tail) if tail.detach(subscription)
      end

      def active(name : String) : Bool
        @mutex.synchronize { @tails.has_key?(name) }
      end

      def count : Int32
        @mutex.synchronize { @tails.size }
      end

      private def release(tail : ConsoleTail) : Nil
        @mutex.synchronize do
          tail.holders -= 1
          next if tail.holders > 0
          tail.stop
          @tails.delete(tail.name) if @tails[tail.name]? == tail
        end
      end
    end
  end
end
