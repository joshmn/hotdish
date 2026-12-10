require "../controller"

module Hotdish
  module Web
    module Controllers
      class TokensController < Controller
        def self.routes : Nil
          get "/system/tokens" do |env|
            TokensController.new(env).index
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/system/tokens" do |env|
            TokensController.new(env).issue
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/system/tokens/:id/revoke" do |env|
            TokensController.new(env).destroy
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
        end

        def index : String?
          page
        end

        def issue : String?
          name = (context.params.body["name"]? || "").strip
          scope = context.params.body["scope"]? || "read"
          begin
            raw, token = Hotdish::Auth::APITokens.create(name, scope, actor(context))
            page(created: raw, created_name: token.name)
          rescue error : Hotdish::Auth::ValidationError
            context.response.status_code = 422
            page(error: error.message, name: name, scope: scope)
          end
        end

        def destroy : String?
          id = context.params.url["id"]?.try(&.to_i64?)
          if id && Hotdish::Auth::APITokens.revoke(id, actor(context))
            redirect_with(context, "/system/tokens", "success", "Token revoked. Anything using it stops working now.")
          else
            redirect_with(context, "/system/tokens", "error", "No active token with that id.")
          end
        end

        private def page(error : String? = nil, created : String? = nil, created_name : String = "", name : String = "", scope : String = "read") : String
          title = "API tokens"
          nav = "tokens"
          tokens = Hotdish::Auth::APITokens.all
          context.response.headers["Cache-Control"] = "no-store" if created
          context.set "scripts", "js/system.js"
          env = context
          render "src/views/system/tokens.ecr", "src/views/layout.ecr"
        end
      end
    end
  end
end
