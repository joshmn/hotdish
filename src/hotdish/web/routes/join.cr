require "kemal"
require "../helpers"
require "../../remote/join"

module Hotdish
  module Web
    module Routes
      module Join
        extend Helpers

        def self.draw : Nil
          get "/join/:token" do |env|
            serve(env)
          end

          get "/join/:token/:action" do |env|
            serve(env)
          end

          post "/join/:token/:action" do |env|
            serve(env)
          end
        end

        def self.serve(env : HTTP::Server::Context) : Nil
          body = env.request.method == "POST" ? read_body(env) : nil
          ip = Web.client_ip(env) || "unknown"
          reply = Remote::Join::Endpoints.handle(env.request.method, env.request.path, env.request.query, body, ip)
          env.response.status_code = reply.status
          env.response.content_type = reply.content_type
          env.response.headers["Cache-Control"] = "no-store"
          env.response.content_length = reply.size
          reply.write_body(env.response)
          nil
        end

        def self.read_body(env : HTTP::Server::Context) : String
          source = env.request.body || return ""
          buffer = IO::Memory.new
          IO.copy(source, buffer, Remote::Join::Endpoints::MAX_BODY)
          buffer.to_s
        end
      end
    end
  end
end
