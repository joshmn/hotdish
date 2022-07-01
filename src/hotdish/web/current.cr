module Hotdish
  module Web
    record CurrentUser,
      user_id : Int64,
      username : String,
      session_id : Int64?,
      csrf_token : String?,
      totp_verified : Bool,
      token_name : String? = nil,
      scope : String = "full" do
      def api_token? : Bool
        !token_name.nil?
      end

      def can_write? : Bool
        scope == "full"
      end
    end
  end
end

class HTTP::Server::Context
  property current_user : Hotdish::Web::CurrentUser? = nil
  property flash_messages : Array({String, String})? = nil
end
