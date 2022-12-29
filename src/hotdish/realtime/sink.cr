require "http/web_socket"
require "./realtime"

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
      def initialize(@socket : HTTP::WebSocket)
        @mutex = Mutex.new
        @closed = false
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
        @mutex.synchronize do
          return if @closed
          @closed = true
          begin
            @socket.close(code, reason)
          rescue IO::Error
            nil
          end
        end
      end

      def closed? : Bool
        @closed || @socket.closed?
      end

      private def write(& : ->) : Nil
        @mutex.synchronize do
          return if @closed
          begin
            yield
          rescue IO::Error
            @closed = true
          end
        end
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
