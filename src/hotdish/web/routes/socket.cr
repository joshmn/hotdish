require "../../realtime/socket"

module Hotdish
  module Web
    module Routes
      module Socket
        extend Helpers

        def self.draw : Nil
          ws "/ws" do |socket, env|
            user = env.current_user
            if user && Web::AuthHandler.same_origin?(env)
              Realtime::Socket.attach(socket, Realtime::Directory.consoles, user.session_id)
            else
              Realtime::Socket.reject(socket, "unauthorized")
            end
          end
        end
      end
    end
  end
end
