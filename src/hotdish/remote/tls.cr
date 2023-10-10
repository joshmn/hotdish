require "../tls_support"
require "openssl"
require "http/client"
require "http/web_socket"
require "base64"
require "./remote"
require "./transport"

module Hotdish
  module Remote
    module TLS
      CONNECT_TIMEOUT = 10.seconds

      def self.base_options(context : OpenSSL::SSL::Context) : Nil
        context.add_options(OpenSSL::SSL::Options.flags(ALL, NO_TLS_V1, NO_TLS_V1_1, NO_SESSION_RESUMPTION_ON_RENEGOTIATION, NO_RENEGOTIATION))
        context.add_modes(OpenSSL::SSL::Modes.flags(AUTO_RETRY, RELEASE_BUFFERS))
      end

      def self.pinned_client(trust_path : String, cert : String? = nil, key : String? = nil, partial_chain : Bool = false) : OpenSSL::SSL::Context::Client
        context = OpenSSL::SSL::Context::Client.insecure
        base_options(context)
        context.verify_mode = OpenSSL::SSL::VerifyMode::PEER
        context.ca_certificates = trust_path
        context.add_x509_verify_flags(OpenSSL::SSL::X509VerifyFlags::PARTIAL_CHAIN) if partial_chain
        context.certificate_chain = cert if cert
        context.private_key = key if key
        context
      end

      def self.unverified_client : OpenSSL::SSL::Context::Client
        context = OpenSSL::SSL::Context::Client.insecure
        base_options(context)
        context.verify_mode = OpenSSL::SSL::VerifyMode::NONE
        context
      end

      def self.server(cert : String, key : String, client_ca : String) : OpenSSL::SSL::Context::Server
        context = OpenSSL::SSL::Context::Server.insecure
        base_options(context)
        context.certificate_chain = cert
        context.private_key = key
        context.ca_certificates = client_ca
        context.verify_mode = OpenSSL::SSL::VerifyMode::PEER
        context
      end

      def self.socket(host : String, port : Int32, context : OpenSSL::SSL::Context::Client, timeout : Time::Span = CONNECT_TIMEOUT) : OpenSSL::SSL::Socket::Client
        tcp = TCPSocket.new(host, port, connect_timeout: timeout)
        begin
          tcp.read_timeout = timeout
          tcp.write_timeout = timeout
          tcp.tcp_nodelay = true
          ssl = OpenSSL::SSL::Socket::Client.new(tcp, context: context, sync_close: true)
          tcp.read_timeout = nil
          ssl
        rescue error
          tcp.close
          raise error
        end
      end

      def self.http(host : String, port : Int32, context : OpenSSL::SSL::Context::Client) : HTTP::Client
        client = HTTP::Client.new(socket(host, port, context), host, port)
        client.read_timeout = 30.seconds
        client
      end

      def self.websocket(host : String, port : Int32, path : String, context : OpenSSL::SSL::Context::Client, timeout : Time::Span = CONNECT_TIMEOUT, max_message : Int32 = CONTROL_MESSAGE_LIMIT) : BoundedWebSocket
        ssl = socket(host, port, context, timeout)
        begin
          key = Base64.strict_encode(Random::Secure.random_bytes(16))
          headers = HTTP::Headers.new
          headers["Host"] = "#{Remote.host_for_url(host)}:#{port}"
          headers["Connection"] = "Upgrade"
          headers["Upgrade"] = "websocket"
          headers["Sec-WebSocket-Version"] = HTTP::WebSocket::Protocol::VERSION
          headers["Sec-WebSocket-Key"] = key
          HTTP::Request.new("GET", path, headers).to_io(ssl)
          ssl.flush
          response = HTTP::Client::Response.from_io(ssl, ignore_body: true)
          raise Error.new("the panel refused the websocket handshake (status #{response.status_code})") unless response.status.switching_protocols?
          raise Error.new("the websocket handshake answer didn't check out") unless response.headers["Sec-WebSocket-Accept"]? == HTTP::WebSocket::Protocol.key_challenge(key)
          socket = BoundedWebSocket.new(HTTP::WebSocket::Protocol.new(ssl, masked: true, sync_close: true))
          socket.max_message = max_message
          socket
        rescue error
          ssl.close rescue nil
          raise error
        end
      end

      def self.parse_url(url : String) : {String, Int32}
        uri = URI.parse(url.includes?("://") ? url : "https://#{url}")
        host = uri.hostname || raise Error.new("panel url has no host")
        {host, uri.port || DEFAULT_PORT}
      end
    end
  end
end
