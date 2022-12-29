require "../../realtime/socket"
require "../../realtime/terminal"
require "../../realtime/vnc"
require "../../realtime/recordings"
require "../../realtime/directory"

module Hotdish
  module Web
    module Routes
      module Terminal
        extend Helpers

        def self.draw : Nil
          Realtime.start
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
            env.set "scripts", "vendor/xterm/xterm.js vendor/xterm/addon-fit.js js/terminal.js"
            render "src/views/terminal/show.ecr", "src/views/layout.ecr"
          end

          get "/vms/:name/vnc" do |env|
            name = env.params.url["name"]
            halt env, 404, "not found" unless Hotdish::VMs::Repo.find_by_name?(name)
            title = "Web console"
            nav = "vms"
            env.set "scripts", "js/vnc.mjs"
            render "src/views/terminal/vnc.ecr", "src/views/layout.ecr"
          end
        end

        def self.draw_recordings : Nil
          get "/recordings/:id" do |env|
            raw = env.params.url["id"]
            download = raw.ends_with?(".cast")
            id = raw.chomp(".cast").to_i64?
            row = id.try { |value| Realtime::Recordings.find(value) }
            path = id.try { |value| Realtime::Recordings.cast_file(value) }
            halt env, 404, "not found" unless id && row && path
            if download
              env.response.headers["Cache-Control"] = "no-store"
              send_file env, path, "application/x-asciicast", filename: "#{row.vm_name}-#{row.id}.cast", disposition: "attachment"
            else
              length = row.ended_at.try { |ended| duration(ended - row.started_at) } || "in progress"
              title = "Recording #{row.id}"
              nav = "vms"
              env.set "scripts", "vendor/xterm/xterm.js js/terminal.js"
              render "src/views/terminal/recording.ecr", "src/views/layout.ecr"
            end
          end
        end

        def self.draw_sockets : Nil
          ws "/ws/terminal/:name" do |socket, env|
            user = env.current_user
            unless user && user.can_write? && Web::AuthHandler.same_origin?(env)
              Realtime::Socket.reject(socket, "unauthorized")
              next
            end
            open_terminal(socket, env, user)
          end

          ws "/ws/vnc/:name" do |socket, env|
            user = env.current_user
            unless user && user.can_write? && Web::AuthHandler.same_origin?(env)
              Realtime::Socket.reject(socket, "unauthorized")
              next
            end
            open_vnc(socket, env, user)
          end
        end

        def self.open_terminal(socket : HTTP::WebSocket, env : HTTP::Server::Context, user : CurrentUser) : Nil
          sink = Realtime::WebSocketSink.new(socket)
          target = Realtime::Directory.target(env.params.url["name"])
          mode = Realtime::Terminal::Mode.parse(env.params.query["mode"]?)
          cols = env.params.query["cols"]?.try(&.to_i?) || 80
          rows = env.params.query["rows"]?.try(&.to_i?) || 24
          idle = Settings.int("terminal.idle_minutes").minutes
          session = Realtime::Terminal::Session.new(target, mode, sink, actor(env), user.session_id, Realtime::Directory.spawner, cols.clamp(1, 1000), rows.clamp(1, 1000), idle)
          socket.on_binary { |bytes| session.input(bytes) }
          socket.on_message { |text| session.control(text) }
          socket.on_close { |_code, _reason| session.close("client closed") }
          session.start
        rescue error : Realtime::NotFound | Host::Error
          refuse(socket, error.message)
        rescue error
          Log.for("terminal").error(exception: error) { "couldn't open the terminal" }
          refuse(socket, "couldn't open the terminal")
        end

        def self.open_vnc(socket : HTTP::WebSocket, env : HTTP::Server::Context, user : CurrentUser) : Nil
          sink = Realtime::WebSocketSink.new(socket)
          target = Realtime::Directory.target(env.params.url["name"])
          idle = Settings.int("terminal.idle_minutes").minutes
          session = Realtime::Vnc::Session.new(target.vm_name, Realtime::Directory.vnc_opener(target), sink, actor(env), user.session_id, idle)
          socket.on_binary { |bytes| session.input(bytes) }
          socket.on_close { |_code, _reason| session.close("client closed") }
          session.start
        rescue error : Realtime::NotFound | Host::Error
          refuse(socket, error.message)
        rescue error
          Log.for("terminal").error(exception: error) { "couldn't open vnc" }
          refuse(socket, "couldn't open the console")
        end

        private def self.refuse(socket : HTTP::WebSocket, message : String?) : Nil
          socket.send({type: "error", message: message || "unavailable"}.to_json) unless socket.closed?
          socket.close(Realtime::CloseCode::ERROR, "unavailable") unless socket.closed?
        rescue IO::Error
          nil
        end
      end
    end
  end
end
