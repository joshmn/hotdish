require "kemal"
require "../helpers"
require "../auth_handler"

module Hotdish
  module Web
    module Routes
      module Tokens
        extend Helpers

        def self.draw : Nil
          get "/system/tokens" do |env|
            page(env)
          end

          post "/system/tokens" do |env|
            create(env)
          end

          post "/system/tokens/:id/revoke" do |env|
            revoke(env)
          end
        end

        def self.page(env : HTTP::Server::Context, error : String? = nil, created : String? = nil, created_name : String = "", name : String = "", scope : String = "read") : String
          title = "API tokens"
          nav = "tokens"
          tokens = Hotdish::Auth::APITokens.all
          env.response.headers["Cache-Control"] = "no-store" if created
          env.set "scripts", "js/system.js"
          render "src/views/system/tokens.ecr", "src/views/layout.ecr"
        end

        def self.create(env : HTTP::Server::Context) : String?
          name = (env.params.body["name"]? || "").strip
          scope = env.params.body["scope"]? || "read"
          begin
            raw, token = Hotdish::Auth::APITokens.create(name, scope, actor(env))
            page(env, created: raw, created_name: token.name)
          rescue error : Hotdish::Auth::ValidationError
            env.response.status_code = 422
            page(env, error: error.message, name: name, scope: scope)
          end
        end

        def self.revoke(env : HTTP::Server::Context) : String?
          id = env.params.url["id"]?.try(&.to_i64?)
          if id && Hotdish::Auth::APITokens.revoke(id, actor(env))
            redirect_with(env, "/system/tokens", "success", "Token revoked. Anything using it stops working now.")
          else
            redirect_with(env, "/system/tokens", "error", "No active token with that id.")
          end
        end
      end
    end
  end
end
