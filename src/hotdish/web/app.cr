require "./framework"
require "./controller"
require "./assets"
require "./helpers"
require "./error_pages"
require "./head_handler"
require "./panel_move_handler"

module Hotdish
  module Web
    class ConfigurationError < Exception
    end

    module App
      Log = ::Log.for("web")
      @@handler : HTTP::Handler? = nil
      @@server : Amber::HTTP2::DualProtocolServer? = nil
      @@config : Config? = nil

      def self.setup(config : Config) : Nil
        @@config = config
        handler
      end

      def self.handler : HTTP::Handler
        @@handler ||= build_handler
      end

      private def self.build_handler : HTTP::Handler
        ENV["AMBER_ENV"] = "production"
        Amber.settings.server.http2.enabled = false
        draw_routes
        Amber::Server.handler.prepare_pipelines
        handlers = [SecurityHeadersHandler.new, HeadHandler.new, ErrorPageHandler.new, AssetHandler.new, RequestGuardHandler.new, PanelMoveHandler.new, AuthHandler.new, CsrfHandler.new, RoutingHandler.new, Sockets::UpgradeHandler.new, Amber::Server.handler] of HTTP::Handler
        handlers.each_cons_pair { |left, right| left.next = right }
        handlers.first
      end

      def self.draw_routes : Nil
        Controllers::HealthController.routes
        Controllers::AuthController.routes
        Controllers::AccountController.routes
        Controllers::DashboardController.routes
        Controllers::SnapshotsController.routes
        Controllers::RescueController.routes
        Controllers::DisksController.routes
        Controllers::JobsController.routes
        Controllers::ScriptsController.routes
        Controllers::NetworkController.routes
        Controllers::PrivateNetworksController.routes
        Controllers::FirewallsController.routes
        Controllers::IsosController.routes
        Controllers::ImagesController.routes
        Controllers::HostTerminalController.routes
        Controllers::SSHKeysController.routes
        Controllers::IntegrationsController.routes
        Controllers::DefaultsController.routes
        Controllers::TokensController.routes
        Controllers::UpdatesController.routes
        Controllers::DriftController.routes
        Controllers::BringInController.routes
        Controllers::LogsController.routes
        Controllers::AuditController.routes
        Controllers::BackupsController.routes
        Controllers::MonitoringController.routes
        Controllers::SearchController.routes
        Controllers::TerminalController.routes
        Controllers::JoinController.routes
        Controllers::VMPowerController.routes
        Controllers::VMConfigurationController.routes
        Controllers::VMNetworkingController.routes
        Controllers::VMAccessController.routes
        Controllers::VMGuestController.routes
        Controllers::VMMovesController.routes
        Controllers::VMManagementController.routes
        Controllers::VMsController.routes
        Controllers::HostEnrollmentController.routes
        Controllers::HostMovesController.routes
        Controllers::HostNetworkingController.routes
        Controllers::HostSettingsController.routes
        Controllers::HostMaintenanceController.routes
        Controllers::HostsController.routes
        Sockets::Events.routes
        Sockets::Terminal.routes
        Sockets::HostTerminal.routes
        Controllers::VMsController.page_routes
        Controllers::HostsController.page_routes
      end

      def self.run : Nil
        config = @@config || raise ConfigurationError.new("configure the web server before starting it")
        server = Amber::Server::BuildHTTPServer.new(handler, Amber.settings.server).perform
        @@server = server
        Amber::Server.bind_tcp_listener(server, config.listen, config.port, false, true)
        server.listen
      end

      def self.stop : Nil
        @@server.try(&.close)
      end
    end

    class RequestGuardHandler
      include HTTP::Handler

      def call(context : HTTP::Server::Context) : Nil
        if Amber::Pipe::Pipeline.content_encoded?(context.request)
          context.response.headers["Accept-Encoding"] = "identity"
          context.response.headers["Connection"] = "close"
          Web.json_error(context, 415, "encoded request bodies aren't supported")
          return
        end
        if Amber::Router::Params.media_type?(context.request.headers["Content-Type"]?, "multipart/form-data")
          RequestData.form(context)
        end
        call_next(context)
      end
    end

    class RoutingHandler
      include HTTP::Handler

      def call(context : HTTP::Server::Context) : Nil
        unless context.request.valid_route?
          allowed = ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"].select do |method|
            Amber::Server.router.match(method, context.request.path).found?
          end
          if allowed.empty?
            context.response.print(ErrorPages.not_found(context))
          else
            context.response.status_code = 405
            context.response.headers["Allow"] = allowed.join(", ")
            context.response.content_type = "text/plain"
            context.response.print("method not allowed")
          end
          return
        end
        call_next(context)
      end
    end

    class SecurityHeadersHandler
      include HTTP::Handler

      def call(context : HTTP::Server::Context) : Nil
        headers = context.response.headers
        headers["X-Frame-Options"] = "DENY"
        headers["X-Content-Type-Options"] = "nosniff"
        headers["Referrer-Policy"] = "same-origin"
        headers["Content-Security-Policy"] = "default-src 'self'; img-src 'self' data:; style-src 'self' 'unsafe-inline'; script-src 'self'; connect-src 'self'; frame-ancestors 'none'"
        call_next(context)
      end
    end
  end
end
