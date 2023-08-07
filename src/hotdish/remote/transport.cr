require "../atomic_flag"
require "http/web_socket"
require "./remote"
require "./protocol"

module Hotdish
  module Remote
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
      @closed = AtomicFlag.new(false)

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
      @closed = AtomicFlag.new(false)

      def initialize(@socket : HTTP::WebSocket)
        @socket.on_message do |text|
          @inbox.send(text) unless closed?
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
      @inbox = Channel(Bytes).new(256)
      @buffer = Bytes.empty
      @write_lock = Mutex.new
      @closed = AtomicFlag.new(false)
      @done = Channel(Nil).new

      def initialize(@socket : HTTP::WebSocket)
        @socket.on_binary do |bytes|
          copy = bytes.dup
          select
          when @inbox.send(copy)
          when timeout(30.seconds)
            close
          end
        rescue Channel::ClosedError
        end
        @socket.on_message do |text|
          @inbox.send(text.to_slice.dup)
        rescue Channel::ClosedError
        end
        @socket.on_close { |_code, _reason| finish }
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
        count
      end

      def write(slice : Bytes) : Nil
        raise IO::Error.new("the stream is closed") if closed?
        @write_lock.synchronize { @socket.send(slice) }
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
