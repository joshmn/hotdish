require "http/web_socket"
require "./remote"
require "./protocol"

module Hotdish
  module Remote
    CONTROL_MESSAGE_LIMIT = 16 * 1024 * 1024
    STREAM_MESSAGE_LIMIT  = 1 * 1024 * 1024

    class BoundedWebSocket < HTTP::WebSocket
      property max_message : Int32 = CONTROL_MESSAGE_LIMIT
      getter? overflowed : Bool = false

      def run : Nil
        loop do
          begin
            info = @ws.receive(@buffer)
          rescue
            @on_close.try &.call(HTTP::WebSocket::CloseCode::AbnormalClosure, "")
            @closed = true
            break
          end
          if info.opcode.close?
            @current_message.write @buffer[0, info.size]
            if info.final
              @on_close.try &.call(HTTP::WebSocket::CloseCode::NormalClosure, "")
              close
              break
            end
            next
          end
          if @current_message.size + info.size > max_message
            @overflowed = true
            @current_message.clear
            @on_close.try &.call(HTTP::WebSocket::CloseCode::MessageTooBig, "message too big")
            close(HTTP::WebSocket::CloseCode::MessageTooBig, "message too big") rescue nil
            break
          end
          @current_message.write @buffer[0, info.size]
          next unless info.final
          message = @current_message
          case info.opcode
          when .ping?
            text = message.to_s
            @on_ping.try &.call(text)
            pong(text) unless closed?
          when .pong?
            @on_pong.try &.call(message.to_s)
          when .text?
            @on_message.try &.call(message.to_s)
          when .binary?
            @on_binary.try &.call(message.to_slice)
          end
          @current_message.clear
        end
      end
    end

    abstract class Transport
      class Closed < Exception
      end

      class Timeout < Exception
      end

      property peer_fingerprint : String? = nil

      abstract def send(text : String) : Nil
      abstract def receive(timeout : Time::Span? = nil) : String?
      abstract def close : Nil
      abstract def closed? : Bool

      def send(frame : Protocol::Frame) : Nil
        send(frame.to_json)
      end
    end

    class MemoryTransport < Transport
      @inbox = Channel(String).new(4096)
      @peer : MemoryTransport? = nil
      @closed = Atomic(Bool).new(false)

      def self.pair : {MemoryTransport, MemoryTransport}
        left = new
        right = new
        left.peer = right
        right.peer = left
        {left, right}
      end

      protected def peer=(value : MemoryTransport) : MemoryTransport
        @peer = value
      end

      def send(text : String) : Nil
        raise Closed.new("the connection is closed") if closed?
        target = @peer || raise Closed.new("no peer is attached")
        raise Closed.new("the other end closed") if target.closed?
        target.deliver(text)
      end

      protected def deliver(text : String) : Nil
        @inbox.send(text)
      rescue Channel::ClosedError
        raise Closed.new("the other end closed")
      end

      def receive(timeout : Time::Span? = nil) : String?
        if timeout
          select
          when text = @inbox.receive?
            text
          when timeout(timeout)
            raise Timeout.new("timed out waiting for a frame")
          end
        else
          @inbox.receive?
        end
      end

      def close : Nil
        return unless @closed.compare_and_set(false, true).last
        @inbox.close
        @peer.try { |other| other.close unless other.closed? }
      end

      def closed? : Bool
        @closed.get
      end
    end

    class WebSocketTransport < Transport
      @inbox = Channel(String).new(4096)
      @write_lock = Mutex.new
      @closed = Atomic(Bool).new(false)

      INBOX_TIMEOUT = 30.seconds

      def initialize(@socket : HTTP::WebSocket)
        @socket.on_message do |text|
          select
          when @inbox.send(text)
          when timeout(INBOX_TIMEOUT)
            close
          end
        rescue Channel::ClosedError
        end
        @socket.on_close { |_code, _reason| shutdown }
      end

      def run : Nil
        spawn(name: "remote-websocket") do
          begin
            @socket.run
          rescue IO::Error | OpenSSL::SSL::Error
          ensure
            shutdown
          end
        end
      end

      def send(text : String) : Nil
        raise Closed.new("the connection is closed") if closed?
        @write_lock.synchronize { @socket.send(text) }
      rescue error : IO::Error | OpenSSL::SSL::Error
        shutdown
        raise Closed.new(error.message)
      end

      def receive(timeout : Time::Span? = nil) : String?
        if timeout
          select
          when text = @inbox.receive?
            text
          when timeout(timeout)
            raise Timeout.new("timed out waiting for a frame")
          end
        else
          @inbox.receive?
        end
      end

      def close : Nil
        shutdown
        @socket.close rescue nil
      end

      def closed? : Bool
        @closed.get
      end

      private def shutdown : Nil
        return unless @closed.compare_and_set(false, true).last
        @inbox.close
      end
    end

    class WebSocketIO < IO
      IDLE_TIMEOUT = 30.minutes
      SEND_TIMEOUT = 30.seconds

      property idle_timeout : Time::Span = IDLE_TIMEOUT
      getter host_id : Int64 = 0_i64

      @inbox = Channel(Bytes).new(256)
      @buffer = Bytes.empty
      @write_lock = Mutex.new
      @closed = Atomic(Bool).new(false)
      @done = Channel(Nil).new
      @last_activity : Atomic(Int64) = Atomic(Int64).new(0_i64)

      def initialize(@socket : HTTP::WebSocket, @host_id : Int64 = 0_i64)
        touch
        @socket.on_binary { |bytes| deliver(bytes.dup) }
        @socket.on_message { |text| deliver(text.to_slice.dup) }
        @socket.on_close { |_code, _reason| finish }
        spawn(name: "remote-stream-idle") { watch_idle }
      end

      private def touch : Nil
        @last_activity.set(Remote.now)
      end

      private def deliver(bytes : Bytes) : Nil
        touch
        select
        when @inbox.send(bytes)
        when timeout(SEND_TIMEOUT)
          close
        end
      rescue Channel::ClosedError
      end

      private def watch_idle : Nil
        until closed?
          sleep 5.seconds
          close if Remote.now - @last_activity.get > @idle_timeout.total_seconds
        end
      end

      def run : Nil
        @socket.run
      rescue IO::Error | OpenSSL::SSL::Error
      ensure
        finish
        @done.close
      end

      def wait : Nil
        @done.receive?
      end

      def read(slice : Bytes) : Int32
        return 0 if slice.empty?
        if @buffer.empty?
          chunk = @inbox.receive?
          return 0 unless chunk
          @buffer = chunk
        end
        count = {slice.size, @buffer.size}.min
        @buffer[0, count].copy_to(slice)
        @buffer = @buffer[count..]
        touch
        count
      end

      def write(slice : Bytes) : Nil
        raise IO::Error.new("the stream is closed") if closed?
        touch
        @write_lock.synchronize { @socket.send(slice) }
      rescue error : OpenSSL::SSL::Error
        finish
        raise IO::Error.new(error.message)
      end

      def send_text(message : String) : Nil
        raise IO::Error.new("the stream is closed") if closed?
        touch
        @write_lock.synchronize { @socket.send(message) }
      rescue error : OpenSSL::SSL::Error
        finish
        raise IO::Error.new(error.message)
      end

      def close : Nil
        return if closed?
        finish
        @socket.close rescue nil
      end

      def closed? : Bool
        @closed.get
      end

      private def finish : Nil
        return unless @closed.compare_and_set(false, true).last
        @inbox.close
      end
    end
  end
end
