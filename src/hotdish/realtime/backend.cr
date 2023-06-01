require "../host"
require "./realtime"
require "./pty"

module Hotdish
  module Realtime
    abstract class Backend
      abstract def read(slice : Bytes) : Int32
      abstract def write(bytes : Bytes) : Nil
      abstract def resize(cols : Int32, rows : Int32) : Nil
      abstract def close : Nil

      def exit_code : Int32?
        nil
      end

      def reports_exit? : Bool
        false
      end
    end

    class PtyBackend < Backend
      def initialize(@pty : Pty)
      end

      def read(slice : Bytes) : Int32
        @pty.io.read(slice)
      rescue IO::Error
        0
      end

      def write(bytes : Bytes) : Nil
        @pty.io.write(bytes)
      end

      def resize(cols : Int32, rows : Int32) : Nil
        @pty.resize(cols, rows)
      end

      def close : Nil
        @pty.terminate
      end

      def exit_code : Int32?
        @pty.wait(3.seconds)
      end

      def reports_exit? : Bool
        true
      end
    end

    class IOBackend < Backend
      def initialize(@io : IO)
      end

      def read(slice : Bytes) : Int32
        @io.read(slice)
      rescue IO::Error
        0
      end

      def write(bytes : Bytes) : Nil
        @io.write(bytes)
        @io.flush
      end

      def resize(cols : Int32, rows : Int32) : Nil
      end

      def close : Nil
        @io.close unless @io.closed?
      rescue IO::Error
        nil
      end
    end

    record Target,
      vm_name : String,
      host : Host,
      tailscale_ip : String?,
      username : String,
      uuid : String? = nil
  end
end
