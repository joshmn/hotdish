require "../realtime/backend"
require "../realtime/root_shell"
require "./transport"

module Hotdish
  module Remote
    class ShellStream < Realtime::Backend
      def initialize(@io : WebSocketIO)
      end

      def read(slice : Bytes) : Int32
        @io.read(slice)
      rescue IO::Error
        0
      end

      def write(bytes : Bytes) : Nil
        @io.write(bytes)
      end

      def resize(cols : Int32, rows : Int32) : Nil
        @io.send_text(Realtime::RootShell.resize_message(cols, rows))
      end

      def close : Nil
        @io.close
      end
    end
  end
end
