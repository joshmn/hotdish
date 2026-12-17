require "./connection_registry"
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
      def self.add(connection : Connection) : Nil
        Hotdish.application.connections.add(connection)
      end

      def self.remove(connection : Connection) : Nil
        Hotdish.application.connections.remove(connection)
      end

      def self.count : Int32
        Hotdish.application.connections.count
      end

      def self.close_for_session(session_id : Int64, reason : String = "signed out") : Int32
        Hotdish.application.connections.close_for_session(session_id, reason)
      end

      def self.close_all(reason : String = "the panel is shutting down") : Int32
        Hotdish.application.connections.close_all(reason)
      end
    end
  end
end
