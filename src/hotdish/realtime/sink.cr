require "../atomic_flag"
require "http/web_socket"
require "./realtime"

class HTTP::WebSocket
  def underlying_io : IO
    @ws.@io
  end
end

module Hotdish
  module Realtime
    abstract class Sink
      abstract def text(message : String) : Nil
      abstract def binary(bytes : Bytes) : Nil
      abstract def ping : Nil
      abstract def close(code : Int32, reason : String) : Nil
      abstract def closed? : Bool
    end

    class WebSocketSink < Sink
      WRITE_TIMEOUT = 10.seconds
      CLOSE_GRACE   = 2.seconds
      MAX_REASON    = 120

      def initialize(@socket : HTTP::WebSocket, write_timeout : Time::Span = WRITE_TIMEOUT, @close_grace : Time::Span = CLOSE_GRACE)
        @io = @socket.underlying_io
        io = @io
        io.write_timeout = write_timeout if io.responds_to?(:write_timeout=)
        @mutex = Mutex.new
        @closed = AtomicFlag.new(false)
      end

      def text(message : String) : Nil
        write { @socket.send(message) }
      end

      def binary(bytes : Bytes) : Nil
        write { @socket.send(bytes) }
      end

      def ping : Nil
        write { @socket.ping }
      end

      def close(code : Int32, reason : String) : Nil
        return unless @closed.compare_and_set(false, true).last
        text = reason.bytesize > MAX_REASON ? reason.byte_slice(0, MAX_REASON).scrub : reason
        spawn(name: "ws-close") do
          begin
            @socket.close(code, text)
          rescue IO::Error
            nil
          end
          sleep @close_grace
          force_close
        end
      end

      def closed? : Bool
        @closed.get || @socket.closed?
      end

      private def write(& : ->) : Nil
        return if closed?
        @mutex.synchronize do
          return if closed?
          begin
            yield
          rescue IO::Error
            @closed.set(true)
            force_close
          end
        end
      end

      private def force_close : Nil
        @io.close unless @io.closed?
      rescue IO::Error
        nil
      end
    end

    module CloseCode
      NORMAL     = 1000
      GOING_AWAY = 1001
      POLICY     = 1008
      ERROR      = 1011
    end
  end
end
