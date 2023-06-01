require "./realtime"

module Hotdish
  module Realtime
    module Connection
      abstract def web_session_id : Int64?
      abstract def shutdown(reason : String) : Nil
    end

    def self.shutdown_all(reason : String = "the panel is shutting down") : Int32
      Connections.close_all(reason)
    end

    module Connections
      @@items = Set(Connection).new
      @@mutex = Mutex.new

      def self.add(connection : Connection) : Nil
        @@mutex.synchronize { @@items << connection }
      end

      def self.remove(connection : Connection) : Nil
        @@mutex.synchronize { @@items.delete(connection) }
      end

      def self.count : Int32
        @@mutex.synchronize { @@items.size }
      end

      def self.close_for_session(session_id : Int64, reason : String = "signed out") : Int32
        targets = @@mutex.synchronize { @@items.select { |item| item.web_session_id == session_id } }
        targets.each(&.shutdown(reason))
        targets.size
      end

      def self.close_all(reason : String = "the panel is shutting down") : Int32
        targets = @@mutex.synchronize { @@items.to_a }
        targets.each(&.shutdown(reason))
        targets.size
      end
    end
  end
end
