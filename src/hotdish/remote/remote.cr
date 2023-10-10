require "json"
require "log"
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

    def self.default_listen : String
      "#{tailscale_address || "127.0.0.1"}:#{DEFAULT_PORT}"
    end

    def self.listen_configured? : Bool
      !Settings.get("agent.listen").to_s.strip.empty?
    end

    def self.listen_address : String
      configured = Settings.get("agent.listen").to_s.strip
      configured.empty? ? default_listen : configured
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

    def self.host_for_fingerprint(fingerprint : String?) : {Int64, String}?
      return nil unless fingerprint
      Hotdish.db.reader.query_one?("SELECT id, name FROM hosts WHERE kind = 'remote' AND (cert_fingerprint = ? OR cert_fingerprint_previous = ?)", fingerprint, fingerprint, as: {Int64, String})
    end

    def self.now : Int64
      Time.utc.to_unix
    end
  end
end
