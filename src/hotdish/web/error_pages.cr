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

      def self.not_found(env : HTTP::Server::Context) : String
        env.response.status_code = 404
        render_for(env, "Page not found", "Nothing lives at this address. The link is old, or whatever was here is gone.", "/", "Go to the dashboard", "not found")
      end

      def self.broken(env : HTTP::Server::Context) : String
        env.response.status_code = 500
        render_for(env, "That page broke", "The panel hit an error loading this page. The details are in the logs. Try again in a minute.", "/", "Go to the dashboard", "Internal Server Error")
      end
    end

    class ErrorPageHandler
      include HTTP::Handler

      def call(context : HTTP::Server::Context) : Nil
        call_next(context)
      rescue Kemal::Exceptions::RouteNotFound
        return if context.response.closed?
        body = ErrorPages.not_found(context)
        context.response.print(body)
      end
    end
  end
end
