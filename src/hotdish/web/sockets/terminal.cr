module Hotdish
  module Web
    module Sockets
      module Terminal
        extend Helpers

        Log = ::Log.for("terminal")

        @@terminal_handler : Amber::WebSockets::Server::Handler? = nil

        def self.terminal_handler : Amber::WebSockets::Server::Handler
          @@terminal_handler ||= Amber::WebSockets::Server::Handler.new("/ws/terminal/:name") do |socket, context|
            user = authorize(socket, context, true)
            open_terminal(socket, context, user) if user
          end
        end

        @@vnc_handler : Amber::WebSockets::Server::Handler? = nil

        def self.vnc_handler : Amber::WebSockets::Server::Handler
          @@vnc_handler ||= Amber::WebSockets::Server::Handler.new("/ws/vnc/:name") do |socket, context|
            user = authorize(socket, context, true)
            open_vnc(socket, context, user) if user
          end
        end

        def self.routes : Nil
          Amber::Server.router.draw :web do
            route :get, "/ws/terminal/:name", Hotdish::Web::Controllers::SocketController, :terminal
            route :get, "/ws/vnc/:name", Hotdish::Web::Controllers::SocketController, :vnc
          end
        end

        def self.authorize(socket : HTTP::WebSocket, context : HTTP::Server::Context, write : Bool) : Auth::Identity?
          user = context.current_user
          denied = Realtime::Access.socket(user, Web::AuthHandler.same_origin?(context), write)
          return user unless denied || user.nil?
          Realtime::Socket.reject(socket, denied || "unauthorized")
          nil
        end

        def self.open_terminal(socket : HTTP::WebSocket, context : HTTP::Server::Context, user : Auth::Identity) : Nil
          sink = Realtime::WebSocketSink.new(socket)
          target = Realtime::Directory.target(context.request.matched_route.params["name"])
          mode = Realtime::Terminal::Mode.parse(context.request.query_params["mode"]?)
          cols = context.request.query_params["cols"]?.try(&.to_i?) || 80
          rows = context.request.query_params["rows"]?.try(&.to_i?) || 24
          idle = Settings.int("terminal.idle_minutes").minutes
          alive = Realtime::Liveness.for(user.session_id, user.token_name)
          session = Realtime::Terminal::Session.new(target, mode, sink, actor(context), user.session_id, Realtime::Directory.spawner, cols.clamp(1, 1000), rows.clamp(1, 1000), idle, alive: alive)
          socket.on_binary { |bytes| session.input(bytes) }
          socket.on_message { |text| session.control(text) }
          socket.on_close { |_code, _reason| session.close("client closed") }
          session.start
        rescue error : Realtime::NotFound | Host::Error
          sink.try(&.close(Realtime::CloseCode::ERROR, error.message || "unavailable"))
        rescue error
          Log.error(exception: error) { "couldn't open the terminal" }
          sink.try(&.close(Realtime::CloseCode::ERROR, "couldn't open the terminal"))
        end

        def self.open_vnc(socket : HTTP::WebSocket, context : HTTP::Server::Context, user : Auth::Identity) : Nil
          sink = Realtime::WebSocketSink.new(socket)
          target = Realtime::Directory.target(context.request.matched_route.params["name"])
          idle = Settings.int("terminal.idle_minutes").minutes
          alive = Realtime::Liveness.for(user.session_id, user.token_name)
          session = Realtime::Vnc::Session.new(target.vm_name, Realtime::Directory.vnc_opener(target), sink, actor(context), user.session_id, idle, alive: alive)
          socket.on_binary { |bytes| session.input(bytes) }
          socket.on_close { |_code, _reason| session.close("client closed") }
          session.start
        rescue error : Realtime::NotFound | Host::Error
          sink.try(&.close(Realtime::CloseCode::ERROR, error.message || "unavailable"))
        rescue error
          Log.error(exception: error) { "couldn't open vnc" }
          sink.try(&.close(Realtime::CloseCode::ERROR, "couldn't open the console"))
        end
      end
    end
  end
end
