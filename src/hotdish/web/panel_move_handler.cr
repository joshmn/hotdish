require "./presenters/application_layout"
require "./presenters/public_layout"
require "./framework"
require "./helpers"
require "../remote/panel_move"

module Hotdish
  module Web
    module PanelMovePage
      extend Helpers
      include Amber::Controller::Helpers::Render

      def self.moved(context : HTTP::Server::Context, moved_to : String, moved_url : String?) : String
        title = "This panel moved"
        public_layout = Presenters::PublicLayout.load(context)
        render "hosts/panel_moved.ecr", layout: "bare.ecr"
      end
    end

    class PanelMoveHandler
      include HTTP::Handler

      OPEN_WHILE_MOVING = ["/login", "/logout"]
      UNSAFE            = ["POST", "PUT", "PATCH", "DELETE"]

      def call(context : HTTP::Server::Context) : Nil
        path = context.request.path
        return call_next(context) if path.starts_with?("/assets/") || path == "/healthz"
        if moved = Remote::PanelMove.moved_to
          context.response.status_code = context.request.method == "GET" ? 200 : 409
          if path.starts_with?("/api/") || path.starts_with?("/agent/")
            context.response.content_type = "text/plain"
            context.response.print("this panel moved to #{moved}")
          else
            context.response.content_type = "text/html"
            context.response.print(PanelMovePage.moved(context, moved, Remote::PanelMove.moved_url))
          end
          return
        end
        if UNSAFE.includes?(context.request.method) && !OPEN_WHILE_MOVING.includes?(path) && Remote::PanelMove.moving?
          context.response.status_code = 409
          context.response.content_type = "text/plain"
          context.response.print("the panel is moving to another machine, so changes wait until that's done")
          return
        end
        call_next(context)
      end
    end
  end
end
