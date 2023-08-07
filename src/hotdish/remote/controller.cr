require "socket"
require "http"
require "http/web_socket"
require "openssl"
require "./remote"
require "./protocol"
require "./transport"
require "./tls"
require "./pki"
require "./enrollment"
require "./liveness"
require "./remote_host"
require "./session"
require "./stream_broker"

module Hotdish
  module Remote
    class Listener
      getter port : Int32 = 0
      getter? closed : Bool = false

      @server : TCPServer? = nil

      def initialize(@host : String, @bind_port : Int32, @context : OpenSSL::SSL::Context::Server, @registry : SessionRegistry, @liveness : Liveness)
      end

      def start : Listener
        server = TCPServer.new(@host, @bind_port)
        @server = server
        @port = server.local_address.port
        spawn(name: "remote-listener") { accept_loop(server) }
        Log.info { "listening for agents on #{@host}:#{@port}" }
        self
      end

      def close : Nil
        @closed = true
        @server.try(&.close)
      end

      private def accept_loop(server : TCPServer) : Nil
        while !closed? && (client = server.accept?)
          spawn(name: "remote-connection") { serve(client) }
        end
      rescue IO::Error
      end

      private def serve(tcp : TCPSocket) : Nil
        ssl = nil
        begin
          tcp.read_timeout = 10.seconds
          tcp.write_timeout = 30.seconds
          tcp.tcp_nodelay = true
          ssl = OpenSSL::SSL::Socket::Server.new(tcp, @context, sync_close: true)
          fingerprint = ssl.peer_certificate.try { |certificate| certificate.digest("sha256").hexstring }
          request = HTTP::Request.from_io(ssl)
          unless request.is_a?(HTTP::Request)
            Listener.respond(ssl, 400, "couldn't read that request")
            return
          end
          route(ssl, tcp, request, fingerprint)
        rescue error : OpenSSL::SSL::Error | IO::Error
          Log.debug { "agent connection dropped: #{error.message}" }
        rescue error
          Log.error(exception: error) { "agent connection crashed" }
        ensure
          ssl.try(&.close) rescue nil
          tcp.close rescue nil
        end
      end

      private def route(ssl : OpenSSL::SSL::Socket::Server, tcp : TCPSocket, request : HTTP::Request, fingerprint : String?) : Nil
        path = request.path
        case
        when path == "/agent/ca" && request.method == "GET"
          Listener.respond(ssl, 200, PKI.ca_pem, "application/x-pem-file")
        when path == "/agent/enroll" && request.method == "POST"
          enroll(ssl, request)
        when path == "/agent/control"
          control(ssl, tcp, request, fingerprint)
        when path.starts_with?("/agent/stream/")
          stream(ssl, tcp, request, fingerprint, path.lchop("/agent/stream/"))
        else
          Listener.respond(ssl, 404, "not found")
        end
      end

      private def enroll(ssl : OpenSSL::SSL::Socket::Server, request : HTTP::Request) : Nil
        length = request.headers["Content-Length"]?.try(&.to_i?) || 0
        return Listener.respond(ssl, 413, {error: "that request is too big"}.to_json, "application/json") if length > 65536
        json = JSON.parse(request.body.try(&.gets_to_end) || "")
        result = Enrollment.redeem(json["token"].as_s, json["csr"].as_s)
        Controller.registry.forget(result.host_id)
        Hosts.unregister(result.host_id)
        Controller.liveness.track(result.host_id)
        Listener.respond(ssl, 200, result.to_json, "application/json")
      rescue error : EnrollmentError
        sleep 1.second
        Listener.respond(ssl, 403, {error: error.message}.to_json, "application/json")
      rescue error : JSON::ParseException | KeyError | TypeCastError
        sleep 1.second
        Listener.respond(ssl, 400, {error: "couldn't read that enrollment request"}.to_json, "application/json")
      end

      private def control(ssl : OpenSSL::SSL::Socket::Server, tcp : TCPSocket, request : HTTP::Request, fingerprint : String?) : Nil
        host = Controller.host_for_fingerprint(fingerprint)
        return Listener.respond(ssl, 401, "that certificate doesn't belong to a host") unless host
        socket = Listener.upgrade(ssl, request) || return
        tcp.read_timeout = nil
        transport = WebSocketTransport.new(socket)
        transport.peer_fingerprint = fingerprint
        transport.run
        remote = @registry.remote_for(host[0], host[1])
        Session.new(host[0], host[1], transport, remote, @liveness, @registry).run
      end

      private def stream(ssl : OpenSSL::SSL::Socket::Server, tcp : TCPSocket, request : HTTP::Request, fingerprint : String?, token : String) : Nil
        host = Controller.host_for_fingerprint(fingerprint)
        return Listener.respond(ssl, 401, "that certificate doesn't belong to a host") unless host
        channel = StreamBroker.claim(token, host[0])
        return Listener.respond(ssl, 404, "no stream is waiting on that token") unless channel
        socket = Listener.upgrade(ssl, request) || return
        tcp.read_timeout = nil
        io = WebSocketIO.new(socket)
        channel.send(io)
        io.run
      end

      def self.upgrade(ssl : IO, request : HTTP::Request) : HTTP::WebSocket?
        key = request.headers["Sec-WebSocket-Key"]?
        unless key && request.headers["Upgrade"]?.try(&.downcase) == "websocket"
          respond(ssl, 400, "this endpoint needs a websocket upgrade")
          return nil
        end
        ssl << "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: #{HTTP::WebSocket::Protocol.key_challenge(key)}\r\n\r\n"
        ssl.flush
        HTTP::WebSocket.new(ssl)
      end

      def self.respond(io : IO, code : Int32, body : String, content_type : String = "text/plain") : Nil
        status = HTTP::Status.new(code)
        io << "HTTP/1.1 #{code} #{status.description}\r\nContent-Type: #{content_type}\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n" << body
        io.flush
      end
    end

    module Controller
      @@registry = SessionRegistry.new
      @@liveness = Liveness.new
      @@listener : Listener? = nil
      @@wired = false

      def self.registry : SessionRegistry
        @@registry
      end

      def self.liveness : Liveness
        @@liveness
      end

      def self.listener : Listener?
        @@listener
      end

      def self.host_for_fingerprint(fingerprint : String?) : {Int64, String}?
        return nil unless fingerprint
        Hotdish.db.reader.query_one?("SELECT id, name FROM hosts WHERE kind = 'remote' AND cert_fingerprint = ?", fingerprint, as: {Int64, String})
      end

      def self.wire(liveness : Liveness = @@liveness) : Nil
        liveness.on_offline = ->(host_id : Int64) { went_offline(host_id) }
        liveness.on_alert = ->(host_id : Int64) { raise_offline_alert(host_id) }
        liveness.on_resolve = ->(host_id : Int64) { resolve_offline_alert(host_id) }
      end

      def self.host_name(host_id : Int64) : String?
        Hotdish.db.reader.query_one?("SELECT name FROM hosts WHERE id = ?", host_id, as: String)
      end

      def self.went_offline(host_id : Int64) : Nil
        Hotdish.db.writer.exec("UPDATE hosts SET status = 'offline' WHERE id = ? AND kind = 'remote'", host_id)
        current = Hosts.get?(host_id)
        Hosts.unregister(host_id) if current.is_a?(RemoteHost)
        Events.publish("host:#{host_id}", "status", {status: "offline"})
        Log.warn { "#{host_name(host_id)} went offline" }
      end

      def self.raise_offline_alert(host_id : Int64) : Nil
        name = host_name(host_id) || return
        Monitoring::Alerts.fire("host_offline", "host:#{name}", "No heartbeat from #{name} for 2 minutes.", host_id)
      end

      def self.resolve_offline_alert(host_id : Int64) : Nil
        name = host_name(host_id) || return
        Monitoring::Alerts.resolve("host_offline", "host:#{name}")
      end

      def self.start : Nil
        PKI.ensure_server(Settings.list("agent.tls_names"))
        wire unless @@wired
        @@wired = true
        Hotdish.db.writer.exec("UPDATE hosts SET status = 'offline' WHERE kind = 'remote'")
        Hotdish.db.reader.query_each("SELECT id FROM hosts WHERE kind = 'remote'") { |rs| @@liveness.track(rs.read(Int64)) }
        host, port = Remote.split_address(Remote.listen_address)
        context = TLS.server(PKI.server_cert_path, PKI.server_key_path, PKI.ca_path)
        @@listener = Listener.new(host, port, context, @@registry, @@liveness).start
        Runtime.every(5.seconds, "remote-liveness") { @@liveness.tick }
        Runtime.every(5.minutes, "remote-config-sync") { push_config_all }
      end

      def self.stop : Nil
        @@listener.try(&.close)
        @@listener = nil
      end

      def self.push_config_all : Nil
        @@registry.sessions.values.each do |session|
          spawn(name: "remote-config-#{session.host_id}") { session.push_config }
        end
      end

      def self.push_config(host_id : Int64) : Nil
        @@registry.get?(host_id).try(&.push_config)
      end

      def self.upgrade_agent(host_id : Int64, actor : Audit::Actor) : Nil
        remote = @@registry.remote?(host_id)
        raise Host::AgentUnavailable.new("that host isn't connected") unless remote && remote.online?
        version = Hotdish::VERSION
        url = Settings.get("agent.upgrade_url", "https://github.com/joshmn/hotdish/releases/download/v%{version}/hotdish-linux-%{arch}")
        url = url.gsub("%{version}", version).gsub("%{arch}", remote.arch)
        remote.self_upgrade(version, url)
        Audit.record("host.upgrade_agent", actor, target: "host:#{remote.name}", details: {"version" => version})
      end

      def self.reset! : Nil
        stop
        @@registry = SessionRegistry.new
        @@liveness = Liveness.new
        @@wired = false
      end
    end
  end
end
