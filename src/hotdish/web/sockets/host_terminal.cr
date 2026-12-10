module Hotdish
  module Web
    module Sockets
      module HostTerminal
        extend Helpers

        Log = ::Log.for("terminal")
        class_property opener : Realtime::HostShell::Opener = Realtime::HostShell::DefaultOpener.new

        @@handler : Amber::WebSockets::Server::Handler? = nil

        def self.handler : Amber::WebSockets::Server::Handler
          @@handler ||= Amber::WebSockets::Server::Handler.new("/ws/hosts/:id/terminal") do |socket, context|
            open(socket, context)
          end
        end

        def self.routes : Nil
          Amber::Server.router.draw :web do
            route :get, "/ws/hosts/:id/terminal", Hotdish::Web::Controllers::SocketController, :host_terminal
          end
        end

        def self.open(socket : HTTP::WebSocket, context : HTTP::Server::Context) : Nil
          user = context.current_user
          denied = Realtime::HostShell.access(user, AuthHandler.same_origin?(context))
          return Realtime::Socket.reject(socket, denied) if denied
          return Realtime::Socket.reject(socket, "unauthorized") unless user
          target = Presenters::HostTerminal.lookup(context.request.matched_route.params["id"]?)
          return Realtime::Socket.reject(socket, "that host doesn't exist") unless target
          unless Realtime::HostShell::Tickets.claim(context.request.query_params["ticket"]? || "", user.session_id, target.id)
            return Realtime::Socket.reject(socket, "this terminal link expired, open it again from the host page")
          end
          host = target.host
          return Realtime::Socket.reject(socket, "#{target.name} isn't connected") unless host
          return Realtime::Socket.reject(socket, "#{target.name} doesn't have a terminal") unless Realtime::HostShell.supported?(host)
          start_session(socket, context, user, host)
        end

        def self.start_session(socket : HTTP::WebSocket, context : HTTP::Server::Context, user : Auth::Identity, host : Host) : Nil
          sink = Realtime::WebSocketSink.new(socket)
          cols = context.request.query_params["cols"]?.try(&.to_i?) || 80
          rows = context.request.query_params["rows"]?.try(&.to_i?) || 24
          idle = Settings.int("terminal.idle_minutes").minutes
          alive = Realtime::Liveness.for(user.session_id, nil)
          session = Realtime::HostShell::Session.new(host, sink, actor(context), user.session_id, opener, cols, rows, idle, alive: alive)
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
