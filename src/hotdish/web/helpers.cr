require "html"
require "uri"
require "./current"

module Hotdish
  module Web
    module Helpers
      def h(value) : String
        HTML.escape(value.to_s)
      end

      def current_user(env : HTTP::Server::Context) : CurrentUser?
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
        env.redirect(path)
        ""
      end

      def bytes(value : Int | Float | Nil) : String
        return "-" unless value
        units = ["B", "KB", "MB", "GB", "TB", "PB"]
        size = value.to_f
        unit = 0
        while size >= 1024 && unit < units.size - 1
          size /= 1024
          unit += 1
        end
        unit == 0 ? "#{size.to_i} B" : "#{size.round(size < 10 ? 1 : 0).to_s.chomp(".0")} #{units[unit]}"
      end

      def rate(value : Int | Float | Nil) : String
        value ? "#{bytes(value)}/s" : "-"
      end

      def percent(value : Float | Int | Nil) : String
        value ? "#{value.to_f.round(1).to_s.chomp(".0")}%" : "-"
      end

      def time_ago(unix : Int64 | Int32 | Nil) : String
        return "never" unless unix
        delta = Time.utc.to_unix - unix.to_i64
        future = delta < 0
        delta = delta.abs
        text = if delta < 60
                 "#{delta}s"
               elsif delta < 3600
                 "#{delta // 60}m"
               elsif delta < 86400
                 "#{delta // 3600}h"
               else
                 "#{delta // 86400}d"
               end
        future ? "in #{text}" : "#{text} ago"
      end

      def timestamp(unix : Int64 | Int32 | Nil) : String
        return "-" unless unix
        Time.unix(unix.to_i64).to_local.to_s("%b %-d, %Y %l:%M %P").gsub("  ", " ")
      end

      def duration(seconds : Int | Float | Nil) : String
        return "-" unless seconds
        total = seconds.to_i64
        return "#{total}s" if total < 60
        return (total % 60).zero? ? "#{total // 60}m" : "#{total // 60}m #{total % 60}s" if total < 3600
        minutes = (total % 3600) // 60
        minutes.zero? ? "#{total // 3600}h" : "#{total // 3600}h #{minutes}m"
      end

      def state_badge(state : String) : String
        css = case state
              when "running", "ready", "succeeded", "ok", "passed", "online", "resolved"
                "bg-success-subtle text-success-emphasis"
              when "failed", "failing", "crashed", "firing", "offline", "error"
                "bg-danger-subtle text-danger-emphasis"
              when "provisioning", "queued", "waiting", "deleting", "catching_up", "warning", "paused", "in shutdown", "shutting_down", "shutdown"
                "bg-warning-subtle text-warning-emphasis"
              when "running_job", "info", "moving", "rescue"
                "bg-info-subtle text-info-emphasis"
              else
                "bg-body-secondary text-body-secondary"
              end
        %(<span class="badge #{css}">#{h(state.tr("_", " "))}</span>)
      end

      def nav_link(label : String, path : String, active : String, key : String, badge : String? = nil) : String
        is_active = active == key
        extra = badge ? %(<span class="text-body-tertiary">#{h(badge)}</span>) : ""
        css = badge ? "nav-link d-flex justify-content-between" : "nav-link"
        css += " active" if is_active
        current = is_active ? %( aria-current="page") : ""
        %(<li class="nav-item"><a class="#{css}" href="#{h(path)}"#{current}>#{h(label)}#{extra}</a></li>)
      end

      def tab_link(label : String, path : String, active : Bool) : String
        css = active ? "nav-link active" : "nav-link"
        current = active ? %( aria-current="page") : ""
        %(<li class="nav-item"><a class="#{css}" href="#{h(path)}"#{current}>#{h(label)}</a></li>)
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
      peer = env.request.remote_address.as?(::Socket::IPAddress).try(&.address)
      return peer unless trusted_proxy?(env)
      forwarded = env.request.headers["X-Forwarded-For"]?.try(&.split(",").last?.try(&.strip))
      forwarded.presence || peer
    end

    def self.trusted_proxy?(env : HTTP::Server::Context) : Bool
      peer = env.request.remote_address.as?(::Socket::IPAddress).try(&.address)
      return false if peer.nil?
      return true if loopback?(peer)
      (Settings.get("panel.trusted_proxies") || "").split(/[\s,]+/).reject(&.empty?).any? { |range| in_range?(peer, range) }
    end

    def self.in_range?(address : String, range : String) : Bool
      base, _, bits = range.partition('/')
      ip = ipv4_value(address.lchop("::ffff:"))
      net = ipv4_value(base)
      return address == range if ip.nil? || net.nil?
      size = bits.empty? ? 32 : (bits.to_i? || return false)
      return false unless 0 <= size <= 32
      mask = size == 0 ? 0_u32 : (0xffffffff_u32 << (32 - size))
      (ip & mask) == (net & mask)
    end

    def self.ipv4_value(address : String) : UInt32?
      parts = address.split('.')
      return nil unless parts.size == 4
      parts.reduce(0_u32) do |acc, part|
        octet = part.to_u8? || return nil
        (acc << 8) | octet
      end
    end

    def self.loopback?(address : String) : Bool
      address.starts_with?("127.") || address == "::1" || address == "::ffff:127.0.0.1"
    end

    def self.add_flash(env : HTTP::Server::Context, kind : String, message : String) : Nil
      list = env.flash_messages ||= read_flash_cookie(env)
      list << {kind, message}
      env.response.cookies << HTTP::Cookie.new(FLASH_COOKIE, URI.encode_www_form(list.to_json), path: "/", http_only: true, samesite: HTTP::Cookie::SameSite::Lax)
    end

    def self.take_flashes(env : HTTP::Server::Context) : Array({String, String})
      list = env.flash_messages || read_flash_cookie(env)
      env.flash_messages = [] of {String, String}
      env.response.cookies << HTTP::Cookie.new(FLASH_COOKIE, "", path: "/", expires: Time.unix(0), http_only: true)
      list
    end

    private def self.read_flash_cookie(env : HTTP::Server::Context) : Array({String, String})
      raw = env.request.cookies[FLASH_COOKIE]?.try(&.value)
      return [] of {String, String} if raw.nil? || raw.empty?
      Array({String, String}).from_json(URI.decode_www_form(raw))
    rescue JSON::ParseException
      [] of {String, String}
    end
  end
end

module Hotdish
  module Web
    def self.firing_alerts_badge : String?
      count = Hotdish.db.reader.query_one("SELECT COUNT(*) FROM alerts WHERE status = 'firing'", as: Int64)
      count > 0 ? count.to_s : nil
    end

    def self.age_key_confirmed? : Bool
      Settings.bool("backup.age_key_confirmed")
    end
  end
end
