module Hotdish
  module Web
    module Sockets
      module Events
        def self.routes : Nil
          Amber::WebSockets::Server::Handler.new("/ws") do |socket, context|
            user = context.current_user
            denied = Realtime::Access.socket(user, Web::AuthHandler.same_origin?(context), false)
            if user && denied.nil?
              Realtime::Socket.attach(socket, Realtime::Directory.consoles, user)
            else
              Realtime::Socket.reject(socket, denied || "unauthorized")
            end
          end
        end
      end
    end
  end
end
