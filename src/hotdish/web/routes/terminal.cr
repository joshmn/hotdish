require "../../realtime/socket"
require "../../realtime/terminal"
require "../../realtime/vnc"
require "../../realtime/recordings"
require "../../realtime/access"
require "../../realtime/liveness"
require "../../realtime/directory"

module Hotdish
  module Web
    module Routes
      module Terminal
        extend Helpers

        Log = ::Log.for("terminal")

        def self.draw : Nil
          draw_pages
          draw_recordings
          draw_sockets
        end

        def self.draw_pages : Nil
          get "/vms/:name/terminal" do |env|
            name = env.params.url["name"]
            halt env, 404, "not found" unless Hotdish::VMs::Repo.find_by_name?(name)
            mode = Realtime::Terminal::Mode.parse(env.params.query["mode"]?).label
            title = "Terminal"
            nav = "vms"
            env.set "styles", "vendor/xterm/xterm.css"
            env.set "scripts", "vendor/xterm/xterm.js vendor/xterm/addon-fit.js js/terminal.js"
            render "src/views/terminal/show.ecr", "src/views/layout.ecr"
          end

          get "/vms/:name/vnc" do |env|
            name = env.params.url["name"]
            halt env, 404, "not found" unless Hotdish::VMs::Repo.find_by_name?(name)
            title = "VNC console"
            nav = "vms"
            env.set "scripts", "js/vnc.mjs"
            render "src/views/terminal/vnc.ecr", "src/views/layout.ecr"
          end

          get "/api/v1/vms/:name/vnc" do |env|
            env.response.content_type = "application/json"
            status, message = vnc_status(env.params.url["name"])
            env.response.status_code = status
            status == 200 ? {ok: true}.to_json : {error: message}.to_json
          end
        end

        def self.draw_recordings : Nil
          get "/recordings/:id" do |env|
            found = Realtime::Access.recording(env.current_user, env.params.url["id"])
            row = found.row
            path = found.path
            halt env, found.status, found.message unless found.status == 200 && row && path
            if found.download
              env.response.headers["Cache-Control"] = "no-store"
              send_file env, path, "application/x-asciicast", filename: "#{row.vm_name}-#{row.id}.cast", disposition: "attachment"
            else
              length = row.ended_at.try { |ended| duration(ended - row.started_at) } || "in progress"
              limit = Realtime::Recordings.player_limit
              title = "Recording #{row.id}"
              nav = row.host? ? "hosts" : "vms"
              env.set "styles", "vendor/xterm/xterm.css"
              env.set "scripts", "vendor/xterm/xterm.js js/terminal.js"
              render "src/views/terminal/recording.ecr", "src/views/layout.ecr"
            end
          end
        end

        def self.draw_sockets : Nil
          ws "/ws/terminal/:name" do |socket, env|
            user = authorize(socket, env, true)
            open_terminal(socket, env, user) if user
          end

          ws "/ws/vnc/:name" do |socket, env|
            user = authorize(socket, env, true)
            open_vnc(socket, env, user) if user
          end
        end

        def self.authorize(socket : HTTP::WebSocket, env : HTTP::Server::Context, write : Bool) : Hotdish::Auth::Identity?
          user = env.current_user
          denied = Realtime::Access.socket(user, Web::AuthHandler.same_origin?(env), write)
          return user unless denied || user.nil?
          Realtime::Socket.reject(socket, denied || "unauthorized")
          nil
        end

        def self.vnc_status(name : String) : {Int32, String}
          vm = Hotdish::VMs::Repo.find_by_name?(name)
          return {404, "no VM named #{name}"} unless vm
          host = Hotdish::Hosts.get?(vm.host_id)
          return {409, "the host for #{name} isn't connected"} unless host && host.online?
          info = host.domain(name)
          return {409, "#{name} isn't defined on its host"} unless info
          return {409, "#{name} isn't running"} unless info.state.up?
          {200, "ok"}
        rescue error : Host::Error
          {409, error.message || "couldn't reach the host"}
        end

        def self.open_terminal(socket : HTTP::WebSocket, env : HTTP::Server::Context, user : Hotdish::Auth::Identity) : Nil
          sink = Realtime::WebSocketSink.new(socket)
          target = Realtime::Directory.target(env.params.url["name"])
          mode = Realtime::Terminal::Mode.parse(env.params.query["mode"]?)
          cols = env.params.query["cols"]?.try(&.to_i?) || 80
          rows = env.params.query["rows"]?.try(&.to_i?) || 24
          idle = Settings.int("terminal.idle_minutes").minutes
          alive = Realtime::Liveness.for(user.session_id, user.token_name)
          session = Realtime::Terminal::Session.new(target, mode, sink, actor(env), user.session_id, Realtime::Directory.spawner, cols.clamp(1, 1000), rows.clamp(1, 1000), idle, alive: alive)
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

        def self.open_vnc(socket : HTTP::WebSocket, env : HTTP::Server::Context, user : Hotdish::Auth::Identity) : Nil
          sink = Realtime::WebSocketSink.new(socket)
          target = Realtime::Directory.target(env.params.url["name"])
          idle = Settings.int("terminal.idle_minutes").minutes
          alive = Realtime::Liveness.for(user.session_id, user.token_name)
          session = Realtime::Vnc::Session.new(target.vm_name, Realtime::Directory.vnc_opener(target), sink, actor(env), user.session_id, idle, alive: alive)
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
