require "../../realtime/socket"
require "../../realtime/access"
require "../../realtime/directory"

module Hotdish
  module Web
    module Routes
      module Socket
        extend Helpers

        def self.draw : Nil
          ws "/ws" do |socket, env|
            user = env.current_user
            denied = Realtime::Access.socket(user, Web::AuthHandler.same_origin?(env), false)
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
