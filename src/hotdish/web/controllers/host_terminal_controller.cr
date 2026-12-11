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

require "../controller"

module Hotdish
  module Web
    module Controllers
      class HostTerminalController < Controller
        def self.routes : Nil
          Amber::Server.router.draw :web do
            route :get, "/hosts/:id/terminal", HostTerminalController, :confirm_page
            route :head, "/hosts/:id/terminal", HostTerminalController, :confirm_page
            route :post, "/hosts/:id/terminal", HostTerminalController, :open_page
          end
        end

        def token_refused? : Bool
          user = context.current_user
          user.nil? || user.api_token? || user.session_id.nil?
        end

        def confirm_page(error : String? = nil, typed : String = "") : String
          return refuse_token if token_refused?
          target = Presenters::HostTerminal.lookup(request.matched_route.params["id"]?)
          return Pages.not_found(context, "hosts", "Host not found", "That host doesn't exist.", "/hosts", "Back to hosts") unless target
          return unavailable(target) unless target.offered?
          online = target.host.try(&.online?) || false
          sessions = Realtime::Recordings.for_host(target.id, 10)
          terminal = Presenters::TerminalPage.load
          idle_minutes = terminal.idle_minutes
          retention_days = terminal.retention_days
          title = "Terminal on #{target.name}"
          nav = "hosts"
          application_layout = Presenters::ApplicationLayout.load(context)
          render "terminal/host_confirm.ecr"
        end

        def open_page : String
          return refuse_token if token_refused?
          target = Presenters::HostTerminal.lookup(request.matched_route.params["id"]?)
          return Pages.not_found(context, "hosts", "Host not found", "That host doesn't exist.", "/hosts", "Back to hosts") unless target
          return unavailable(target) unless target.offered?
          typed = (RequestData.form(context)["confirm_name"]? || "").strip
          unless typed == target.name
            context.response.status_code = 422
            return confirm_page("Type #{target.name} to open the terminal.", typed)
          end
          host = target.host
          unless host && host.online?
            context.response.status_code = 409
            return confirm_page("#{target.name} isn't connected right now. Try again once it's back online.", typed)
          end
          session_id = context.current_user.try(&.session_id) || return refuse_token
          ticket = Realtime::HostShell::Tickets.issue(session_id, target.id)
          socket = Presenters::HostTerminal.socket_path(target.id, ticket)
          terminal = Presenters::TerminalPage.load
          idle_minutes = terminal.idle_minutes
          title = "Terminal on #{target.name}"
          nav = "hosts"
          context.page.styles = "vendor/xterm/xterm.css"
          context.page.scripts = "vendor/xterm/xterm.js vendor/xterm/addon-fit.js js/terminal.js"
          application_layout = Presenters::ApplicationLayout.load(context)
          render "terminal/host.ecr"
        end

        def refuse_token : String
          context.response.status_code = 403
          context.response.content_type = "text/plain"
          "api tokens can't open a host terminal"
        end

        def unavailable(target : Presenters::HostTerminal::Target) : String
          title = "No terminal"
          nav = "hosts"
          heading = "No terminal for #{target.name}"
          message = "The panel can open a terminal on hosts you added to it, and on its own machine unless the panel runs in a container. #{target.name} isn't one of those."
          back_href = "/hosts/#{target.id}"
          back_label = "Back to #{target.name}"
          context.response.status_code = 404
          application_layout = Presenters::ApplicationLayout.load(context)
          render "vms/not_found.ecr"
        end
      end
    end
  end
end
