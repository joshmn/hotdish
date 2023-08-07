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
        def initialize(@panel_url : String)
        end

        def context : OpenSSL::SSL::Context::Client
          TLS.pinned_client(Files.controller, Files.certificate, Files.key, partial_chain: true)
        end

        def control : Transport
          host, port = TLS.parse_url(@panel_url)
          socket = TLS.websocket(host, port, "/agent/control", context)
          transport = WebSocketTransport.new(socket)
          transport.run
          transport
        end

        def stream(token : String) : HTTP::WebSocket
          host, port = TLS.parse_url(@panel_url)
          TLS.websocket(host, port, "/agent/stream/#{token}", context)
        end
      end
    end
  end
end
