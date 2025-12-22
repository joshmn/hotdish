require "kemal"
require "uri"
require "../helpers"
require "../auth_handler"
require "../presenters/pages"
require "../../hosts"
require "../../settings"
require "../../realtime/socket"
require "../../realtime/host_shell"
require "../../realtime/recordings"
require "../../realtime/liveness"

module Hotdish
  module Web
    module Routes
      module HostTerminal
        extend Helpers

        Log = ::Log.for("terminal")

        record Target, id : Int64, name : String, kind : String, host : Host? do
          def remote? : Bool
            kind == "remote"
          end

          def offered? : Bool
            remote? || Realtime::HostShell.supported?(host)
          end
        end

        class_property opener : Realtime::HostShell::Opener = Realtime::HostShell::DefaultOpener.new

        def self.draw : Nil
          get "/hosts/:id/terminal" do |env|
            confirm_page(env)
          end

          post "/hosts/:id/terminal" do |env|
            open_page(env)
          end

          ws "/ws/hosts/:id/terminal" do |socket, env|
            open_socket(socket, env)
          end
        end

        def self.lookup(raw : String?) : Target?
          id = raw.try(&.to_i64?)
          return unless id
          row = Hotdish.db.reader.query_one?("SELECT name, kind FROM hosts WHERE id = ?", id, as: {String, String})
          return unless row
          Target.new(id, row[0], row[1], Hotdish::Hosts.get?(id))
        end

        def self.path(id : Int64) : String
          "/hosts/#{id}/terminal"
        end

        def self.socket_path(id : Int64, ticket : String) : String
          "/ws/hosts/#{id}/terminal?ticket=#{URI.encode_www_form(ticket)}"
        end

        def self.token_refused?(env : HTTP::Server::Context) : Bool
          user = env.current_user
          user.nil? || user.api_token? || user.session_id.nil?
        end

        def self.confirm_page(env : HTTP::Server::Context, error : String? = nil, typed : String = "") : String
          return refuse_token(env) if token_refused?(env)
          target = lookup(env.params.url["id"]?)
          return Pages.not_found(env, "hosts", "Host not found", "That host doesn't exist.", "/hosts", "Back to hosts") unless target
          return unavailable(env, target) unless target.offered?
          online = target.host.try(&.online?) || false
          sessions = Realtime::Recordings.for_host(target.id, 10)
          idle_minutes = Settings.int("terminal.idle_minutes")
          retention_days = Settings.int("terminal.recording_retention_days")
          title = "Terminal on #{target.name}"
          nav = "hosts"
          render "src/views/terminal/host_confirm.ecr", "src/views/layout.ecr"
        end

        def self.open_page(env : HTTP::Server::Context) : String
          return refuse_token(env) if token_refused?(env)
          target = lookup(env.params.url["id"]?)
          return Pages.not_found(env, "hosts", "Host not found", "That host doesn't exist.", "/hosts", "Back to hosts") unless target
          return unavailable(env, target) unless target.offered?
          typed = (env.params.body["confirm_name"]? || "").strip
          unless typed == target.name
            env.response.status_code = 422
            return confirm_page(env, "Type #{target.name} to open the terminal.", typed)
          end
          host = target.host
          unless host && host.online?
            env.response.status_code = 409
            return confirm_page(env, "#{target.name} isn't connected right now. Try again once it's back online.", typed)
          end
          session_id = env.current_user.try(&.session_id) || return refuse_token(env)
          ticket = Realtime::HostShell::Tickets.issue(session_id, target.id)
          socket = socket_path(target.id, ticket)
          idle_minutes = Settings.int("terminal.idle_minutes")
          title = "Terminal on #{target.name}"
          nav = "hosts"
          env.set "styles", "vendor/xterm/xterm.css"
          env.set "scripts", "vendor/xterm/xterm.js vendor/xterm/addon-fit.js js/terminal.js"
          render "src/views/terminal/host.ecr", "src/views/layout.ecr"
        end

        def self.refuse_token(env : HTTP::Server::Context) : String
          env.response.status_code = 403
          env.response.content_type = "text/plain"
          "api tokens can't open a host terminal"
        end

        def self.unavailable(env : HTTP::Server::Context, target : Target) : String
          title = "No terminal"
          nav = "hosts"
          heading = "No terminal for #{target.name}"
          message = "The panel can open a terminal on servers it manages through the agent, and on the server it runs on when it isn't in a container. #{target.name} isn't one of those."
          back_href = "/hosts/#{target.id}"
          back_label = "Back to #{target.name}"
          env.response.status_code = 404
          render "src/views/vms/not_found.ecr", "src/views/layout.ecr"
        end

        def self.open_socket(socket : HTTP::WebSocket, env : HTTP::Server::Context) : Nil
          user = env.current_user
          denied = Realtime::HostShell.access(user, AuthHandler.same_origin?(env))
          return Realtime::Socket.reject(socket, denied) if denied
          return Realtime::Socket.reject(socket, "unauthorized") unless user
          target = lookup(env.params.url["id"]?)
          return Realtime::Socket.reject(socket, "that host doesn't exist") unless target
          unless Realtime::HostShell::Tickets.claim(env.params.query["ticket"]? || "", user.session_id, target.id)
            return Realtime::Socket.reject(socket, "this terminal link expired, open it again from the host page")
          end
          host = target.host
          return Realtime::Socket.reject(socket, "#{target.name} isn't connected") unless host
          return Realtime::Socket.reject(socket, "#{target.name} doesn't have a terminal") unless Realtime::HostShell.supported?(host)
          start_session(socket, env, user, host)
        end

        def self.start_session(socket : HTTP::WebSocket, env : HTTP::Server::Context, user : CurrentUser, host : Host) : Nil
          sink = Realtime::WebSocketSink.new(socket)
          cols = env.params.query["cols"]?.try(&.to_i?) || 80
          rows = env.params.query["rows"]?.try(&.to_i?) || 24
          idle = Settings.int("terminal.idle_minutes").minutes
          alive = Realtime::Liveness.for(user.session_id, nil)
          session = Realtime::HostShell::Session.new(host, sink, actor(env), user.session_id, opener, cols, rows, idle, alive: alive)
          socket.on_binary { |bytes| session.input(bytes) }
          socket.on_message { |text| session.control(text) }
          socket.on_close { |_code, _reason| session.close("client closed") }
          session.start
        rescue error
          Log.error(exception: error) { "couldn't open a host terminal" }
          sink.try(&.close(Realtime::CloseCode::ERROR, "couldn't open the terminal"))
        end
      end
    end
  end
end
