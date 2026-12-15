require "./presenters/application_layout"
require "./presenters/public_layout"
require "./framework"
require "./helpers"
require "./current"

module Hotdish
  module Web
    module ErrorPages
      extend Helpers
      include Amber::Controller::Helpers::Render

      PLAIN_PREFIXES = ["/api", "/agent", "/join", "/healthz", "/assets", "/ws"]

      def self.plain?(context : HTTP::Server::Context) : Bool
        path = context.request.path
        PLAIN_PREFIXES.any? { |prefix| path == prefix || path.starts_with?("#{prefix}/") }
      end

      def self.signed_in?(context : HTTP::Server::Context) : Bool
        user = context.current_user
        !user.nil? && !user.api_token? && user.totp_verified
      end

      def self.render_for(context : HTTP::Server::Context, heading : String, message : String, back_href : String, back_label : String, plain : String) : String
        context.response.content_type = "text/plain"
        return plain if plain?(context)
        context.response.content_type = "text/html"
        title = heading
        nav = ""
        if signed_in?(context)
          application_layout = Presenters::ApplicationLayout.load(context)
          render "vms/not_found.ecr"
        else
          public_layout = Presenters::PublicLayout.load(context)
          render "vms/not_found.ecr", layout: "bare.ecr"
        end
      rescue
        context.response.content_type = "text/plain"
        plain
      end

      def self.not_found(context : HTTP::Server::Context) : String
        context.response.status_code = 404
        render_for(context, "Page not found", "Nothing lives at this address. The link is old, or whatever was here is gone.", "/", "Go to the dashboard", "not found")
      end

      def self.broken(context : HTTP::Server::Context) : String
        context.response.status_code = 500
        render_for(context, "That page broke", "The panel hit an error loading this page. The details are in the logs. Try again in a minute.", "/", "Go to the dashboard", "Internal Server Error")
      end
    end

    class ErrorPageHandler
      include HTTP::Handler

      Log = ::Log.for("web.errors")

      def call(context : HTTP::Server::Context) : Nil
        call_next(context)
      rescue error : Halt
        raise error if context.response.headers_sent?
        context.response.status_code = error.status
        context.response.print(error.body)
      rescue error : RequestData::PayloadTooLarge
        raise error if context.response.headers_sent?
        Web.json_error(context, 413, "the request body is too large")
      rescue error : Amber::Exceptions::ParameterLimitExceeded
        raise error if context.response.headers_sent?
        status = error.limit_name.ends_with?("_body_bytes") ? 413 : 400
        Web.json_error(context, status, "the request exceeds a parameter limit")
      rescue error : RequestData::BadRequest | Amber::Exceptions::BadRequest
        raise error if context.response.headers_sent?
        Web.json_error(context, 400, "the request body is invalid")
      rescue error : HTTP::Server::ClientError
        raise error
      rescue error
        raise error if context.response.headers_sent?
        Log.error(exception: error) { "request failed" }
        if context.request.path.starts_with?("/api/")
          Web.json_error(context, 500, "the panel hit an error, check the logs")
        else
          context.response.print(ErrorPages.broken(context))
        end
      ensure
        context.request.delete_uploaded_files
      end
    end
  end
end
