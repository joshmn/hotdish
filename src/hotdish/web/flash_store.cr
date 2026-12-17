module Hotdish
  module Web
    class FlashStore
      def add_flash(env : HTTP::Server::Context, kind : String, message : String) : Nil
        list = env.flash_messages ||= read_flash_cookie(env)
        list << {kind, message}
        env.response.cookies << HTTP::Cookie.new(FLASH_COOKIE, URI.encode_www_form(list.to_json), path: "/", http_only: true, samesite: HTTP::Cookie::SameSite::Lax)
      end

      def take_flashes(env : HTTP::Server::Context) : Array({String, String})
        list = env.flash_messages || read_flash_cookie(env)
        env.flash_messages = [] of {String, String}
        env.response.cookies << HTTP::Cookie.new(FLASH_COOKIE, "", path: "/", expires: Time.unix(0), http_only: true)
        list
      end

      private def read_flash_cookie(env : HTTP::Server::Context) : Array({String, String})
        raw = env.request.cookies[FLASH_COOKIE]?.try(&.value)
        return [] of {String, String} if raw.nil? || raw.empty?
        Array({String, String}).from_json(URI.decode_www_form(raw))
      rescue JSON::ParseException
        [] of {String, String}
      end
    end
  end
end
