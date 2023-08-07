require "json"
require "log"
require "../core"

module Hotdish
  module Remote
    Log = ::Log.for("remote")

    MIN_AGENT_VERSION = "0.1.0"
    DEFAULT_LISTEN    = "0.0.0.0:8041"
    PROTOCOL_VERSION  = 1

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

    def self.listen_address : String
      Settings.get("agent.listen", DEFAULT_LISTEN)
    end

    def self.split_address(address : String) : {String, Int32}
      index = address.rindex(':') || raise Error.new("agent.listen has to look like host:port")
      host = address[0, index]
      port = address[index + 1..].to_i? || raise Error.new("the port in agent.listen isn't a number")
      {host.empty? ? "0.0.0.0" : host, port}
    end

    def self.now : Int64
      Time.utc.to_unix
    end
  end
end
