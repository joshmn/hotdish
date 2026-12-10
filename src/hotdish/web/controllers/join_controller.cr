require "../controller"
require "../../remote/join"

module Hotdish
  module Web
    module Controllers
      class JoinController < Controller
        def self.routes : Nil
          Amber::Server.router.draw :web do
            route :get, "/join/:token", JoinController, :serve
            route :head, "/join/:token", JoinController, :serve
            route :get, "/join/:token/:action", JoinController, :serve
            route :head, "/join/:token/:action", JoinController, :serve
            route :post, "/join/:token/:action", JoinController, :serve
          end
        end

        def serve : String
          body = context.request.method == "POST" ? read_body : nil
          ip = Web.client_ip(context) || "unknown"
          reply = Remote::Join::Endpoints.handle(context.request.method, context.request.path, context.request.query, body, ip)
          context.response.status_code = reply.status
          context.response.content_type = reply.content_type
          context.response.headers["Cache-Control"] = "no-store"
          context.response.content_length = reply.size
          reply.write_body(context.response)
          ""
        end

        def read_body : String
          source = context.request.body || return ""
          buffer = IO::Memory.new
          IO.copy(source, buffer, Remote::Join::Endpoints::MAX_BODY)
          buffer.to_s
        end
      end
    end
  end
end
