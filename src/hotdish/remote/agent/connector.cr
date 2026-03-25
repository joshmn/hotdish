require "http/web_socket"
require "../remote"
require "../transport"
require "../tls"
require "./link"

module Hotdish
  module Remote
    module Agent
      abstract class Connector
        abstract def control : Transport
        abstract def stream(token : String) : HTTP::WebSocket
      end

      class TLSConnector < Connector
        @mutex = Mutex.new
        @urls : Array(String)
        @current : String

        def initialize(urls : Array(String))
          raise Error.new("this agent has no panel address to dial") if urls.empty?
          @urls = urls
          @current = urls.first
        end

        def self.new(url : String) : TLSConnector
          new([url])
        end

        def urls : Array(String)
          @mutex.synchronize { @urls.dup }
        end

        def urls=(value : Array(String)) : Array(String)
          raise Error.new("this agent has no panel address to dial") if value.empty?
          @mutex.synchronize { @urls = value }
        end

        def current_url : String
          @mutex.synchronize { @current }
        end

        def context : OpenSSL::SSL::Context::Client
          TLS.pinned_client(Files.controller, Files.certificate, Files.key, partial_chain: true)
        end

        def control : Transport
          failures = [] of String
          urls.each do |url|
            begin
              host, port = TLS.parse_url(url)
              socket = TLS.websocket(host, port, "/agent/control", context)
              @mutex.synchronize { @current = url }
              Log.info { "reached the panel at #{url} after the earlier addresses failed" } unless failures.empty?
              transport = WebSocketTransport.new(socket)
              transport.run
              return transport
            rescue error : Error | IO::Error | Socket::Error | OpenSSL::Error
              failures << "#{url} (#{error.message})"
            end
          end
          raise Error.new("couldn't reach the panel at #{failures.join(" or ")}")
        end

        def stream(token : String) : HTTP::WebSocket
          host, port = TLS.parse_url(current_url)
          TLS.websocket(host, port, "/agent/stream/#{token}", context)
        end
      end
    end
  end
end
