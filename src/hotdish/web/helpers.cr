require "./helpers/navigation"
require "./helpers/badges"
require "./helpers/format"
require "./client_address"
require "./flash_store"
require "../byte_size"
require "../duration_text"
require "html"
require "uri"
require "./current"
require "./assets"
require "../remote/panel_move"

module Hotdish
  module Web
    def self.redirect(context : HTTP::Server::Context, path : String, status : Int32 = 302) : Nil
      context.response.status_code = status
      context.response.headers["Location"] = path
    end

    module Helpers
      include Navigation
      include Badges
      include Format

      def h(value) : String
        HTML.escape(value.to_s)
      end

      def current_user(env : HTTP::Server::Context) : Auth::Identity?
        env.current_user
      end

      def actor(env : HTTP::Server::Context) : Audit::Actor
        user = env.current_user
        Audit::Actor.new(user.try(&.username) || "anonymous", Web.client_ip(env), user.try(&.token_name))
      end

      def csrf_token(env : HTTP::Server::Context) : String
        env.current_user.try(&.csrf_token) || ""
      end

      def csrf_field(env : HTTP::Server::Context) : String
        %(<input type="hidden" name="_csrf" value="#{h(csrf_token(env))}">)
      end

      def flash(env : HTTP::Server::Context, kind : String, message : String) : Nil
        Web.add_flash(env, kind, message)
      end

      def flashes(env : HTTP::Server::Context) : Array({String, String})
        Web.take_flashes(env)
      end

      def redirect_with(env : HTTP::Server::Context, path : String, kind : String, message : String) : String
        flash(env, kind, message)
        Web.redirect(env, path)
        ""
      end

      def asset(path : String) : String
        "/assets/#{path}?v=#{AssetHandler::STAMP}"
      end

      def page_head(title : String, actions : String = "") : String
        %(<div class="d-flex flex-wrap align-items-center gap-2 mb-4"><h1 class="mb-0">#{h(title)}</h1>#{actions}</div>)
      end

      def selected(condition : Bool) : String
        condition ? " selected" : ""
      end

      def checked(condition : Bool) : String
        condition ? " checked" : ""
      end
    end

    extend Helpers

    FLASH_COOKIE = "hotdish_flash"

    def self.client_ip(env : HTTP::Server::Context) : String?
      ClientAddress.new.client_ip(env)
    end

    def self.trusted_proxy?(env : HTTP::Server::Context) : Bool
      ClientAddress.new.trusted_proxy?(env)
    end

    def self.in_range?(address : String, range : String) : Bool
      ClientAddress.new.in_range?(address, range)
    end

    def self.ipv4_value(address : String) : UInt32?
      ClientAddress.new.ipv4_value(address)
    end

    def self.loopback?(address : String) : Bool
      ClientAddress.new.loopback?(address)
    end

    def self.add_flash(env : HTTP::Server::Context, kind : String, message : String) : Nil
      FlashStore.new.add_flash(env, kind, message)
    end

    def self.take_flashes(env : HTTP::Server::Context) : Array({String, String})
      FlashStore.new.take_flashes(env)
    end
  end
end
