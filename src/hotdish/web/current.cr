require "../auth/identity"

module Hotdish
  module Web
    class PageContext
      property scripts : String = ""
      property styles : String = ""
    end
  end
end

class HTTP::Server::Context
  property current_user : Hotdish::Auth::Identity? = nil
  property flash_messages : Array({String, String})? = nil
  getter page : Hotdish::Web::PageContext = Hotdish::Web::PageContext.new
  property form_document : HTTP::Params? = nil
  property json_document : Hash(String, JSON::Any)? = nil
end
