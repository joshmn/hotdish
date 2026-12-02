require "kemal"
require "./helpers"
require "./current"

module Hotdish
  module Web
    module ErrorPages
      extend Helpers

      PLAIN_PREFIXES = ["/api", "/agent", "/join", "/healthz", "/assets", "/ws"]

      def self.plain?(env : HTTP::Server::Context) : Bool
        path = env.request.path
        PLAIN_PREFIXES.any? { |prefix| path == prefix || path.starts_with?("#{prefix}/") }
      end

      def self.signed_in?(env : HTTP::Server::Context) : Bool
        user = env.current_user
        !user.nil? && !user.api_token? && user.totp_verified
      end

      def self.render_for(env : HTTP::Server::Context, heading : String, message : String, back_href : String, back_label : String, plain : String) : String
        env.response.content_type = "text/plain"
        return plain if plain?(env)
        env.response.content_type = "text/html"
        title = heading
        nav = ""
        if signed_in?(env)
          render "src/views/vms/not_found.ecr", "src/views/layout.ecr"
        else
          render "src/views/vms/not_found.ecr", "src/views/bare.ecr"
        end
      rescue
        env.response.content_type = "text/plain"
        plain
      end
    end
  end
end
