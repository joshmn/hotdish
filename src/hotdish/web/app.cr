require "./kemal_support"
require "kemal"
require "./assets"
require "./helpers"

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
        add_handler SecurityHeadersHandler.new
        add_handler AuthHandler.new
        add_handler CsrfHandler.new
        draw_routes
      end

      def self.draw_routes : Nil
        Routes::Health.draw
        Routes::Auth.draw
        Routes::Account.draw
        Routes::Dashboard.draw
        Routes::VMs.draw
        Routes::Snapshots.draw
        Routes::Rescue.draw
        Routes::Disks.draw
        Routes::Jobs.draw
        Routes::Scripts.draw
        Routes::Network.draw
        Routes::PrivateNetworks.draw
        Routes::Firewalls.draw
        Routes::Hosts.draw
        Routes::Isos.draw
        Routes::Images.draw
        Routes::HostTerminal.draw
        Routes::SSHKeys.draw
        Routes::Integrations.draw
        Routes::Defaults.draw
        Routes::Tokens.draw
        Routes::Updates.draw
        Routes::Drift.draw
        Routes::Logs.draw
        Routes::Audit.draw
        Routes::Backups.draw
        Routes::Monitoring.draw
        Routes::Search.draw
        Routes::Socket.draw
        Routes::Terminal.draw
        Routes::Agent.draw
        Routes::Join.draw
        error 404 do |env|
          env.response.content_type = "text/plain"
          "not found"
        end
        error 403 do |env|
          env.response.content_type = "text/plain"
          "forbidden"
        end
      end

      def self.run : Nil
        Kemal.run(args: [] of String)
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
