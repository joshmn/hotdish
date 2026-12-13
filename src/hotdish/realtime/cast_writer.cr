require "json"
require "./realtime"
require "./utf8_buffer"

module Hotdish
  module Realtime
    class CastWriter
      Log = ::Log.for("realtime.recording")

      MARKER_RESERVE = 256

      getter cols : Int32
      getter rows : Int32

      def initialize(@io : IO, @cols : Int32, @rows : Int32, title : String, timestamp : Int64 = Time.utc.to_unix, @clock : Clock = Realtime.clock, @max_bytes : Int64? = nil)
        @started = @clock.call
        @utf8 = Utf8Buffer.new
        @mutex = Mutex.new
        @closed = false
        @truncated = false
        @bytes = 0_i64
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
        @bytes = header.bytesize.to_i64 + 1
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
          begin
            @io.close
          rescue error : IO::Error
            Log.warn { "couldn't finish a terminal recording: #{error.message}" }
          end
        end
      end

      def closed? : Bool
        @closed
      end

      def truncated? : Bool
        @truncated
      end

      def bytes : Int64
        @bytes
      end

      private def write_event(kind : String, data : String) : Nil
        return if @truncated
        elapsed = (@clock.call - @started).total_seconds.round(6)
        line = JSON.build do |json|
          json.array do
            json.number elapsed
            json.string kind
            json.string data
          end
        end
        cap = @max_bytes
        if cap && @bytes + line.bytesize + 1 > cap - MARKER_RESERVE
          @truncated = true
          marker = JSON.build do |json|
            json.array do
              json.number elapsed
              json.string "m"
              json.string "recording cut off at the size limit"
            end
          end
          @io << marker << '\n'
          @io.flush
          @bytes += marker.bytesize + 1
          return
        end
        @io << line << '\n'
        @io.flush
        @bytes += line.bytesize + 1
      rescue error : IO::Error
        @truncated = true
        Log.warn { "stopped a terminal recording, it couldn't be written: #{error.message}" }
      end
    end
  end
end
