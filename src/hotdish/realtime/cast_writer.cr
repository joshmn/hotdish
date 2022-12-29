require "json"
require "./realtime"
require "./utf8_buffer"

module Hotdish
  module Realtime
    class CastWriter
      getter cols : Int32
      getter rows : Int32

      def initialize(@io : IO, @cols : Int32, @rows : Int32, title : String, timestamp : Int64 = Time.utc.to_unix, @clock : Clock = Realtime.clock)
        @started = @clock.call
        @utf8 = Utf8Buffer.new
        @mutex = Mutex.new
        @closed = false
        header = JSON.build do |json|
          json.object do
            json.field "version", 2
            json.field "width", @cols
            json.field "height", @rows
            json.field "timestamp", timestamp
            json.field "title", title
            json.field "env" do
              json.object do
                json.field "TERM", "xterm-256color"
              end
            end
          end
        end
        @io << header << '\n'
        @io.flush
      end

      def output(bytes : Bytes) : Nil
        @mutex.synchronize do
          return if @closed
          text = @utf8.feed(bytes)
          write_event("o", text) unless text.empty?
        end
      end

      def resize(cols : Int32, rows : Int32) : Nil
        @mutex.synchronize do
          return if @closed
          @cols = cols
          @rows = rows
          write_event("r", "#{cols}x#{rows}")
        end
      end

      def close : Nil
        @mutex.synchronize do
          return if @closed
          text = @utf8.flush
          write_event("o", text) unless text.empty?
          @closed = true
          @io.close
        end
      end

      def closed? : Bool
        @closed
      end

      private def write_event(kind : String, data : String) : Nil
        elapsed = (@clock.call - @started).total_seconds.round(6)
        line = JSON.build do |json|
          json.array do
            json.number elapsed
            json.string kind
            json.string data
          end
        end
        @io << line << '\n'
        @io.flush
      end
    end
  end
end
