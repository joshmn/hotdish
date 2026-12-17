module Hotdish
  module Realtime
    class ConnectionRegistry
      @items = Set(Connection).new
      @mutex = Mutex.new

      def add(connection : Connection) : Nil
        @mutex.synchronize { @items << connection }
      end

      def remove(connection : Connection) : Nil
        @mutex.synchronize { @items.delete(connection) }
      end

      def count : Int32
        @mutex.synchronize { @items.size }
      end

      def close_for_session(session_id : Int64, reason : String = "signed out") : Int32
        targets = @mutex.synchronize { @items.select { |item| item.web_session_id == session_id } }
        targets.each(&.shutdown(reason))
        targets.size
      end

      def close_all(reason : String = "the panel is shutting down") : Int32
        targets = @mutex.synchronize { @items.to_a }
        targets.each(&.shutdown(reason))
        targets.size
      end
    end
  end
end
