require "kemal"
require "./assets"
require "./helpers"
require "./error_pages"
require "./panel_move_handler"

module Hotdish
  module Web
    module App
      Log = ::Log.for("web")

      def self.setup(config : Config) : Nil
        Kemal.config.env = "production"
        Kemal.config.host_binding = config.listen
        Kemal.config.port = config.port
        Kemal.config.serve_static = false
        Kemal.config.logging = false
        Kemal.config.shutdown_message = false
        Kemal.config.powered_by_header = false
        add_handler AssetHandler.new
        add_handler ErrorPageHandler.new
        add_handler SecurityHeadersHandler.new
        add_handler PanelMoveHandler.new
        add_handler AuthHandler.new
        add_handler CsrfHandler.new
        draw_routes
        draw_error_pages
      end

      def self.draw_routes : Nil
        Controllers::HealthController.routes
        Controllers::AuthController.routes
        Controllers::AccountController.routes
        Controllers::DashboardController.routes
        Controllers::VMsController.routes
        Controllers::SnapshotsController.routes
        Controllers::RescueController.routes
        Controllers::DisksController.routes
        Controllers::JobsController.routes
        Controllers::ScriptsController.routes
        Controllers::NetworkController.routes
        Controllers::PrivateNetworksController.routes
        Controllers::FirewallsController.routes
        Controllers::HostsController.routes
        Controllers::IsosController.routes
        Controllers::ImagesController.routes
        Routes::HostTerminal.draw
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
        Routes::Socket.draw
        Routes::Terminal.draw
        Routes::Agent.draw
        Controllers::JoinController.routes
        Controllers::VMsController.page_routes
        Controllers::HostsController.page_routes
      end

      def self.draw_error_pages : Nil
        error Exception do |env, _|
          ErrorPages.broken(env)
        end
      end

      def self.run : Nil
        Kemal.run(args: [] of String, trap_signal: false)
      end

      def self.stop : Nil
        Kemal.stop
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
