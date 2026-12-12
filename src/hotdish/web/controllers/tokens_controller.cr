require "../controller"
require "../api/reference"

module Hotdish
  module Web
    module Controllers
      class TokensController < Controller
        def self.routes : Nil
          Amber::Server.router.draw :web do
            route :get, "/system/tokens", TokensController, :index
            route :head, "/system/tokens", TokensController, :index
            route :post, "/system/tokens", TokensController, :issue
            route :get, "/system/tokens/reference", TokensController, :reference
            route :head, "/system/tokens/reference", TokensController, :reference
            route :get, "/system/tokens/openapi.json", TokensController, :openapi
            route :head, "/system/tokens/openapi.json", TokensController, :openapi
            route :post, "/system/tokens/:id/revoke", TokensController, :destroy
          end
        end

        def index : String?
          page
        end

        def reference : String
          title = "API reference"
          nav = "tokens"
          context.page.scripts = "js/api_reference.js"
          application_layout = Presenters::ApplicationLayout.load(context)
          render "system/api_reference.ecr"
        end

        def openapi : String
          response.content_type = "application/json"
          Api::Reference.json
        end

        def issue : String?
          name = (RequestData.form(context)["name"]? || "").strip
          scope = RequestData.form(context)["scope"]? || "read"
          begin
            raw, token = Hotdish::Auth::APITokens.create(name, scope, actor(context))
            page(created: raw, created_name: token.name)
          rescue error : Hotdish::Auth::ValidationError
            context.response.status_code = 422
            page(error: error.message, name: name, scope: scope)
          end
        end

        def destroy : String?
          id = request.matched_route.params["id"]?.try(&.to_i64?)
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
          context.page.scripts = "js/system.js"
          application_layout = Presenters::ApplicationLayout.load(context)
          render "system/tokens.ecr"
        end
      end
    end
  end
end
