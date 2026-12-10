require "../controller"

module Hotdish
  module Web
    module Controllers
      class SocketController < Controller
        def terminal : String
          upgrade(Sockets::Terminal.terminal_handler)
        end

        def vnc : String
          upgrade(Sockets::Terminal.vnc_handler)
        end

        def host_terminal : String
          upgrade(Sockets::HostTerminal.handler)
        end

        private def upgrade(handler : Amber::WebSockets::Server::Handler) : String
          abort!(404, "not found") unless context.websocket?
          handler.call(context)
          ""
        end
      end
    end
  end
end
