require "../auth/identity"

class HTTP::Server::Context
  property current_user : Hotdish::Auth::Identity? = nil
  property flash_messages : Array({String, String})? = nil
end
