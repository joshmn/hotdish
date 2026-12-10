module Hotdish
  module Auth
    record Identity,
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
