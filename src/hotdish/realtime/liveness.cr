require "../database"
require "./realtime"

module Hotdish
  module Realtime
    module Liveness
      INTERVAL = 5.seconds

      def self.session_alive?(session_id : Int64) : Bool
        Hotdish.db.reader.query_one?("SELECT 1 FROM sessions WHERE id = ? AND expires_at > CAST(strftime('%s', 'now') AS INTEGER)", session_id, as: Int32) == 1
      end

      def self.token_alive?(token_name : String) : Bool
        Hotdish.db.reader.query_one?("SELECT 1 FROM api_tokens WHERE name = ? AND revoked_at IS NULL", token_name, as: Int32) == 1
      end

      def self.for(session_id : Int64?, token_name : String?) : Proc(Bool)
        ->do
          if session_id
            Liveness.session_alive?(session_id)
          elsif token_name
            Liveness.token_alive?(token_name)
          else
            false
          end
        end
      end
    end
  end
end
