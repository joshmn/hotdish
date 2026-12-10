module Hotdish
  module Web
    module Sockets
      class UpgradeHandler
        include HTTP::Handler

        def call(context : HTTP::Server::Context) : Nil
          route = context.request.matched_route.payload?
          if context.websocket? && route && route.controller == Controllers::SocketController.name
            route.call(context)
          else
            call_next(context)
          end
        end
      end
    end
  end
end
