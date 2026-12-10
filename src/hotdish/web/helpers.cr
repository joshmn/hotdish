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
      def h(value) : String
        HTML.escape(value.to_s)
      end

      def current_user(env : HTTP::Server::Context) : Hotdish::Auth::Identity?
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

      def asset(path : String) : String
        "/assets/#{path}?v=#{AssetHandler::STAMP}"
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

      def bytes_pair(part : Int | Float, whole : Int | Float) : String
        left = bytes(part)
        right = bytes(whole)
        number, _, unit = left.partition(' ')
        right.ends_with?(" #{unit}") ? "#{number} of #{right}" : "#{left} of #{right}"
      end

      def since_words(unix : Int64 | Int32 | Nil, now : Int64 = Time.utc.to_unix) : String
        return "ever" unless unix
        delta = (now - unix.to_i64).clamp(0_i64, Int64::MAX)
        count, unit = if delta < 60
                        {delta, "second"}
                      elsif delta < 3600
                        {delta // 60, "minute"}
                      elsif delta < 86400
                        {delta // 3600, "hour"}
                      else
                        {delta // 86400, "day"}
                      end
        "#{count} #{count == 1 ? unit : "#{unit}s"}"
      end

      def rate(value : Int | Float | Nil) : String
        value ? "#{bytes(value)}/s" : "-"
      end

      def percent(value : Float | Int | Nil) : String
        value ? "#{value.to_f.round(:ties_away).to_i}%" : "-"
      end

      def time_ago(unix : Int64 | Int32 | Nil) : String
        return "never" unless unix
        delta = Time.utc.to_unix - unix.to_i64
        future = delta < 0
        delta = delta.abs
        text = if delta < 60
                 "#{delta} s"
               elsif delta < 3600
                 "#{delta // 60} min"
               elsif delta < 86400
                 "#{delta // 3600} h"
               else
                 days = delta // 86400
                 days == 1 ? "1 day" : "#{days} days"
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
        return "#{total} s" if total < 60
        return (total % 60).zero? ? "#{total // 60} min" : "#{total // 60} min #{total % 60} s" if total < 3600
        minutes = (total % 3600) // 60
        minutes.zero? ? "#{total // 3600} h" : "#{total // 3600} h #{minutes} min"
      end

      def state_dot(state : String) : String
        kind = case state
               when "running", "ready", "succeeded", "ok", "passed", "online", "resolved"
                 "success"
               when "failed", "failing", "crashed", "firing", "offline", "error"
                 "danger"
               when "provisioning", "queued", "waiting", "deleting", "catching_up", "reconnecting", "warning", "paused", "in shutdown", "shutting_down", "shutdown"
                 "warning"
               when "running_job", "info", "moving", "rescue"
                 "primary"
               else
                 "secondary"
               end
        label = state.tr("_", " ")
        %(<span class="d-inline-flex align-items-center gap-2"><span class="dot bg-#{kind}"></span>#{h(label[0..0].upcase + label[1..])}</span>)
      end

      def state_badge(state : String) : String
        state_dot(state)
      end

      def status_dot(kind : String, text : String) : String
        %(<span class="d-inline-flex align-items-center gap-2"><span class="dot bg-#{h(kind)}"></span>#{h(text)}</span>)
      end

      def label_badge(text : String, kind : String = "secondary") : String
        css = case kind
              when "warning" then "bg-warning-subtle text-warning-emphasis border border-warning-subtle"
              when "danger"  then "bg-danger-subtle text-danger-emphasis border border-danger-subtle"
              when "success" then "bg-success-subtle text-success-emphasis border border-success-subtle"
              when "primary" then "bg-primary-subtle text-primary-emphasis border border-primary-subtle"
              else                "bg-body-secondary text-body-secondary border"
              end
        %(<span class="badge #{css}">#{h(text)}</span>)
      end

      def page_head(title : String, actions : String = "") : String
        %(<div class="d-flex flex-wrap align-items-center gap-2 mb-4"><h1 class="mb-0">#{h(title)}</h1>#{actions}</div>)
      end

      NAV_GROUPS = {
        "network"          => "network",
        "private_networks" => "network",
        "firewalls"        => "network",
        "images"           => "library",
        "scripts"          => "library",
        "ssh-keys"         => "library",
        "jobs"             => "activity",
        "audit"            => "activity",
        "logs"             => "activity",
        "integrations"     => "settings",
        "defaults"         => "settings",
        "drift"            => "settings",
        "tokens"           => "settings",
        "updates"          => "settings",
        "account"          => "settings",
      }

      def nav_group(nav : String) : String
        NAV_GROUPS.fetch(nav, nav)
      end

      SECTION_TABS = {
        "network"    => {"Network sections", [{"ips", "IP addresses", "/system/network"}, {"private", "Private networks", "/network/private"}, {"firewalls", "Firewalls", "/network/firewalls"}]},
        "library"    => {"Library sections", [{"images", "Images", "/system/images"}, {"scripts", "Startup scripts", "/scripts"}, {"keys", "SSH keys", "/system/ssh-keys"}]},
        "monitoring" => {"Monitoring sections", [{"alerts", "Alerts", "/monitoring"}, {"checks", "Checks", "/monitoring/checks"}, {"rules", "Rules", "/monitoring/rules"}, {"channels", "Channels", "/monitoring/channels"}]},
        "activity"   => {"Activity sections", [{"jobs", "Jobs", "/jobs"}, {"upcoming", "Upcoming", "/jobs/upcoming"}, {"audit", "Audit log", "/audit"}, {"logs", "Logs", "/system/logs"}]},
      }

      def section_tabs(set : String, current : String) : String
        label, items = SECTION_TABS[set]
        links = items.map { |(key, text, path)| tab_link(text, path, key == current) }.join("\n  ")
        %(<ul class="nav nav-underline border-bottom mb-4 flex-nowrap overflow-x-auto text-nowrap tabs-scroll" data-tabs-scroll aria-label="#{h(label)}">\n  #{links}\n</ul>)
      end

      SETTINGS_NAV = [{"integrations", "Integrations", "/system/integrations"}, {"defaults", "Defaults", "/system/defaults"}, {"tokens", "API tokens", "/system/tokens"}, {"drift", "Drift", "/system/drift"}, {"updates", "Updates", "/system/updates"}, {"account", "Account and 2FA", "/account"}]

      def side_nav(items : Array({String, String, String}), current : String, label : String = "Sections") : String
        links = items.map { |(key, text, path)| tab_link(text, path, key == current) }.join("\n  ")
        %(<ul class="nav nav-pills flex-column gap-1" aria-label="#{h(label)}">\n  #{links}\n</ul>)
      end

      def settings_nav(current : String) : String
        side_nav(SETTINGS_NAV, current, "Settings sections")
      end

      def nav_link(label : String, path : String, active : String, key : String) : String
        is_active = nav_group(active) == key
        css = is_active ? "nav-link active" : "nav-link"
        current = is_active ? %( aria-current="page") : ""
        %(<li class="nav-item"><a class="#{css}" href="#{h(path)}"#{current}>#{h(label)}</a></li>)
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

    def self.running_jobs_count : Int64
      Hotdish.db.reader.query_one("SELECT COUNT(*) FROM jobs WHERE status IN ('queued', 'waiting', 'running')", as: Int64)
    end

    def self.age_key_confirmed? : Bool
      Settings.bool("backup.age_key_confirmed")
    end
  end
end
