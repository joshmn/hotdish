require "json"
require "log"
require "uri"
require "socket"
require "../core"

module Hotdish
  module Remote
    Log = ::Log.for("remote")

    MIN_AGENT_VERSION = "0.1.0"
    DEFAULT_PORT      = 8041
    PROTOCOL_VERSION  =    1

    class Error < Exception
    end

    class ProtocolError < Error
    end

    class EnrollmentError < Error
    end

    class PKIError < Error
    end

    def self.version_parts(version : String) : Array(Int32)
      version.lstrip('v').split('-').first.split('.').map { |part| part.to_i? || 0 }
    end

    def self.version_at_least?(version : String, minimum : String = MIN_AGENT_VERSION) : Bool
      left = version_parts(version)
      right = version_parts(minimum)
      size = {left.size, right.size}.max
      size.times do |index|
        a = left[index]? || 0
        b = right[index]? || 0
        return a > b if a != b
      end
      true
    end

    def self.tailscale_address : String?
      result = Shell.run("ip", ["-4", "-o", "addr", "show", "dev", "tailscale0"], timeout: 5.seconds)
      return nil unless result.success?
      result.stdout.match(/inet (\d+\.\d+\.\d+\.\d+)/).try(&.[1])
    end

    class_property listener_restart : Proc(String?) = -> { nil.as(String?) }
    class_property checkins_changed : Proc(Nil) = -> { }
    class_property panel_role : Role = Role::All
    class_property panel_firewall : String = "/etc/hotdish/hotdish.nft"

    def self.different_build?(version : String?, build : String?, panel_version : String = Hotdish::VERSION, panel_build : String = Hotdish::BUILD) : Bool
      return false if version.nil? || build.nil? || build.empty? || panel_build.empty?
      version == panel_version && build != panel_build
    end

    def self.behind_panel?(version : String?, panel : String = Hotdish::VERSION) : Bool
      return false if version.nil? || version.strip.empty?
      !version_at_least?(version, panel)
    end

    def self.firewall_blocks_agent_port?(port : Int32, path : String = panel_firewall) : Bool
      return false unless panel_role.in?(Role::Controller, Role::All) && public?
      text = begin
        File.read(path)
      rescue File::Error
        return false
      end
      return false unless text.includes?("policy drop")
      !text.matches?(/tcp dport (?:\{[^}]*\b#{port}\b[^}]*\}|#{port}\b) accept/)
    end

    def self.announce_vms(host_id : Int64, override : String?) : Nil
      Hotdish.db.reader.query_all("SELECT name, status FROM vms WHERE host_id = ?", host_id, as: {String, String}).each do |(name, status)|
        Events.publish("vm:#{name}", "state", {status: override || status})
      end
    end

    def self.remember_public_name(url : String) : Nil
      host = URI.parse(url).hostname || return
      names = Settings.list("agent.tls_names")
      return if names.includes?(host)
      Settings.set("agent.tls_names", (names + [host]).join(", "))
    end

    def self.public? : Bool
      Settings.string("agent.connect") == "public"
    end

    def self.default_listen(tailscale : String? = tailscale_address, environment : String? = ENV["HOTDISH_AGENT_LISTEN"]?, public : Bool = public?) : String
      if value = environment.try(&.strip).presence
        return with_port(value)
      end
      return "0.0.0.0:#{DEFAULT_PORT}" if public
      "#{tailscale || "127.0.0.1"}:#{DEFAULT_PORT}"
    end

    def self.with_port(address : String, port : Int32 = DEFAULT_PORT) : String
      return address if address.matches?(/:\d+\z/) && (address.count(':') == 1 || address.matches?(/\]:\d+\z/))
      "#{host_for_url(address)}:#{port}"
    end

    def self.listen_port : Int32
      configured = Settings.get("agent.listen").to_s.strip.presence || ENV["HOTDISH_AGENT_LISTEN"]?.try(&.strip).presence
      return DEFAULT_PORT unless configured
      split_address(with_port(configured))[1]
    rescue Error
      DEFAULT_PORT
    end

    def self.public_url_for(text : String, port : Int32 = DEFAULT_PORT) : String
      value = text.strip
      raise Error.new("enter the address your hosts should use to reach this panel, like 203.0.113.10 or panel.example.com") if value.empty?
      value = value.lchop("https://").lchop("http://").rstrip('/')
      raise Error.new("enter only the address, with no path") if value.includes?('/')
      host = value
      chosen = port
      if value.starts_with?('[')
        close = value.index(']') || raise Error.new("that address opens with [ but never closes with ]")
        host = value[1...close]
        rest = value[close + 1..]
        chosen = rest.lchop(':').to_i? || raise Error.new("the port after the address isn't a number") unless rest.empty?
      elsif value.count(':') == 1
        host, _, number = value.partition(':')
        chosen = number.to_i? || raise Error.new("the port after the address isn't a number")
      end
      raise Error.new("the port has to be between 1 and 65535") unless 1 <= chosen <= 65535
      unless Socket::IPAddress.valid?(host) || host.matches?(/\A[A-Za-z0-9](?:[A-Za-z0-9-]{0,62}[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]{0,62}[A-Za-z0-9])?)*\z/)
        raise Error.new("#{host.size > 60 ? "that" : host} doesn't look like an IP address or a DNS name")
      end
      "https://#{host_for_url(host)}:#{chosen}"
    end

    def self.listen_configured? : Bool
      !Settings.get("agent.listen").to_s.strip.empty?
    end

    def self.listen_address : String
      configured = Settings.get("agent.listen").to_s.strip
      configured.empty? ? default_listen : with_port(configured)
    end

    def self.split_address(address : String) : {String, Int32}
      index = address.rindex(':') || raise Error.new("agent.listen has to look like host:port")
      host = address[0, index].strip("[]")
      port = address[index + 1..].to_i? || raise Error.new("the port in agent.listen isn't a number")
      raise Error.new("agent.listen needs an address before the port") if host.empty?
      {host, port}
    end

    def self.host_for_url(host : String) : String
      host.includes?(':') && !host.starts_with?('[') ? "[#{host}]" : host
    end

    def self.url_host(header : String) : String
      value = header.strip
      return value[0, value.index(']').not_nil! + 1] if value.starts_with?('[') && value.includes?(']')
      value.split(':').first
    end

    def self.dial_host(header : String) : String
      host = url_host(header)
      return host unless host.downcase == Tailscale::PanelNode.host?
      bound = split_address(listen_address)[0]
      return host_for_url(bound) unless bound.in?("0.0.0.0", "::") || bound == "::1" || bound.starts_with?("127.")
      tailscale_address || ""
    rescue Error
      ""
    end

    def self.host_for_fingerprint(fingerprint : String?) : {Int64, String}?
      return nil unless fingerprint
      Hotdish.db.reader.query_one?("SELECT id, name FROM hosts WHERE kind = 'remote' AND (cert_fingerprint = ? OR cert_fingerprint_previous = ?)", fingerprint, fingerprint, as: {Int64, String})
    end

    def self.now : Int64
      Time.utc.to_unix
    end
  end
end
