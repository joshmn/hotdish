require "../../realtime/socket"
require "../../realtime/terminal"
require "../../realtime/vnc"
require "../../realtime/recordings"
require "../../realtime/access"
require "../../realtime/liveness"
require "../../realtime/directory"

require "../controller"

module Hotdish
  module Web
    module Controllers
      class TerminalController < Controller
        def self.routes : Nil
          Amber::Server.router.draw :web do
            route :get, "/vms/:name/terminal", TerminalController, :show
            route :head, "/vms/:name/terminal", TerminalController, :show
            route :get, "/vms/:name/vnc", TerminalController, :vnc
            route :head, "/vms/:name/vnc", TerminalController, :vnc
            route :get, "/api/v1/vms/:name/vnc", TerminalController, :vnc_status
            route :head, "/api/v1/vms/:name/vnc", TerminalController, :vnc_status
            route :get, "/recordings/:id", TerminalController, :recording
            route :head, "/recordings/:id", TerminalController, :recording
          end
        end

        def show : String
          name = request.matched_route.params["name"]
          abort! 404, "not found" unless Hotdish::VMs::Repo.find_by_name?(name)
          mode = Realtime::Terminal::Mode.parse(request.query_params["mode"]?).label
          title = "Terminal"
          nav = "vms"
          context.page.styles = "vendor/xterm/xterm.css"
          context.page.scripts = "vendor/xterm/xterm.js vendor/xterm/addon-fit.js js/terminal.js"
          terminal = Presenters::TerminalPage.load
          popout_href = "#{Presenters::VMPresenter.path(name)}/terminal?mode=#{mode}"
          application_layout = Presenters::ApplicationLayout.load(context)
          render "terminal/show.ecr"
        end

        def vnc : String
          name = request.matched_route.params["name"]
          abort! 404, "not found" unless Hotdish::VMs::Repo.find_by_name?(name)
          title = "VNC console"
          nav = "vms"
          context.page.scripts = "js/vnc.mjs"
          application_layout = Presenters::ApplicationLayout.load(context)
          render "terminal/vnc.ecr"
        end

        def vnc_status : String
          context.response.content_type = "application/json"
          status, message = Presenters::Terminal.vnc_status(request.matched_route.params["name"])
          context.response.status_code = status
          status == 200 ? {ok: true}.to_json : {error: message}.to_json
        end

        def recording : String
          found = Realtime::Access.recording(context.current_user, request.matched_route.params["id"])
          row = found.row
          path = found.path
          abort! found.status, found.message unless found.status == 200 && row && path
          if found.download
            context.response.headers["Cache-Control"] = "no-store"
            send_file path, "application/x-asciicast", filename: "#{row.vm_name}-#{row.id}.cast", disposition: "attachment"
          else
            length = row.ended_at.try { |ended| duration(ended - row.started_at) } || "in progress"
            limit = Realtime::Recordings.player_limit
            title = "Recording #{row.id}"
            nav = row.host? ? "hosts" : "vms"
            context.page.styles = "vendor/xterm/xterm.css"
            context.page.scripts = "vendor/xterm/xterm.js js/terminal.js"
            kept_until = Presenters::TerminalPage.load.kept_until(row.started_at)
            application_layout = Presenters::ApplicationLayout.load(context)
            render "terminal/recording.ecr"
          end
        end
      end
    end
  end
end
