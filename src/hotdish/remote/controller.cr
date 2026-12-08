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
require "./releases"
require "./reattach"
require "./join"

module Hotdish
  module Remote
    class Listener
      MAX_CONNECTIONS = 256
      MAX_PER_IP      =  16
      HANDSHAKE_LIMIT = 10.seconds
      MAX_BODY        = 65536

      getter port : Int32 = 0
      getter host : String
      getter bind_port : Int32
      getter? closed : Bool = false

      @server : TCPServer? = nil
      @total = 0
      @per_ip = Hash(String, Int32).new(0)
      @counts = Mutex.new

      def initialize(@host : String, @bind_port : Int32, @context : OpenSSL::SSL::Context::Server, @registry : SessionRegistry, @liveness : Liveness, @handshake_limit : Time::Span = HANDSHAKE_LIMIT, @max_connections : Int32 = MAX_CONNECTIONS, @max_per_ip : Int32 = MAX_PER_IP, @control_limit : Int32 = CONTROL_MESSAGE_LIMIT, @stream_limit : Int32 = STREAM_MESSAGE_LIMIT)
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

      def connections : Int32
        @counts.synchronize { @total }
      end

      private def admit(address : String) : Bool
        @counts.synchronize do
          return false if @total >= @max_connections || @per_ip[address] >= @max_per_ip
          @total += 1
          @per_ip[address] += 1
          true
        end
      end

      private def release(address : String) : Nil
        @counts.synchronize do
          @total -= 1
          count = @per_ip[address] - 1
          count <= 0 ? @per_ip.delete(address) : (@per_ip[address] = count)
        end
      end

      private def accept_loop(server : TCPServer) : Nil
        while !closed? && (client = server.accept?)
          address = client.remote_address.address rescue "unknown"
          if admit(address)
            spawn(name: "remote-connection") do
              begin
                serve(client)
              ensure
                release(address)
              end
            end
          else
            client.close rescue nil
          end
        end
      rescue IO::Error
      end

      private def serve(tcp : TCPSocket) : Nil
        ssl = nil
        settled = Channel(Nil).new(1)
        spawn(name: "remote-handshake-deadline") do
          select
          when settled.receive?
          when timeout(@handshake_limit)
            tcp.close rescue nil
          end
        end
        begin
          tcp.read_timeout = @handshake_limit
          tcp.write_timeout = 30.seconds
          tcp.tcp_nodelay = true
          ssl = OpenSSL::SSL::Socket::Server.new(tcp, @context, sync_close: true)
          fingerprint = ssl.peer_certificate.try { |certificate| certificate.digest("sha256").hexstring }
          request = HTTP::Request.from_io(ssl, max_request_line_size: 8192, max_headers_size: 16384)
          settled.send(nil)
          case request
          when HTTP::Request
            if request.headers.has_key?("Transfer-Encoding")
              Listener.respond(ssl, 400, "transfer-encoding isn't accepted here")
            else
              route(ssl, tcp, request, fingerprint)
            end
          else
            Listener.respond(ssl, 400, "couldn't read that request")
          end
        rescue error : OpenSSL::SSL::Error | IO::Error
          Log.debug { "agent connection dropped: #{error.message}" }
        rescue error
          Log.error(exception: error) { "agent connection crashed" }
        ensure
          settled.close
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
        when path.starts_with?("/agent/release/") && request.method == "GET"
          release(ssl, tcp, path.lchop("/agent/release/"), fingerprint)
        when Join::Endpoints.join_path?(path)
          join(ssl, tcp, request)
        else
          Listener.respond(ssl, 404, "not found")
        end
      end

      def self.read_body(request : HTTP::Request, limit : Int32 = MAX_BODY) : String?
        length = request.headers["Content-Length"]?.try(&.to_i?)
        return nil unless length && length >= 0 && length <= limit
        body = request.body || return nil
        text = IO::Sized.new(body, length.to_i64).gets_to_end
        text.bytesize == length ? text : nil
      end

      private def enroll(ssl : OpenSSL::SSL::Socket::Server, request : HTTP::Request) : Nil
        length = request.headers["Content-Length"]?.try(&.to_i?)
        return Listener.respond(ssl, 411, {error: "send a Content-Length header"}.to_json, "application/json") unless length
        return Listener.respond(ssl, 413, {error: "that request is too big"}.to_json, "application/json") if length > MAX_BODY
        text = Listener.read_body(request) || return Listener.respond(ssl, 400, {error: "couldn't read that enrollment request"}.to_json, "application/json")
        json = JSON.parse(text)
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

      private def join(ssl : OpenSSL::SSL::Socket::Server, tcp : TCPSocket, request : HTTP::Request) : Nil
        body = request.method == "POST" ? (Listener.read_body(request, Join::Endpoints::MAX_BODY) || "") : nil
        ip = tcp.remote_address.address rescue "unknown"
        reply = Join::Endpoints.handle(request.method, request.path, request.query, body, ip)
        tcp.read_timeout = nil
        tcp.write_timeout = 5.minutes
        ssl << "HTTP/1.1 #{reply.status} #{HTTP::Status.new(reply.status).description}\r\nContent-Type: #{reply.content_type}\r\nContent-Length: #{reply.size}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        reply.write_body(ssl)
        ssl.flush
      end

      private def release(ssl : OpenSSL::SSL::Socket::Server, tcp : TCPSocket, rest : String, fingerprint : String?) : Nil
        return Listener.respond(ssl, 401, "that certificate doesn't belong to a host") unless Remote.host_for_fingerprint(fingerprint)
        tag, _, name = rest.partition("/")
        return Listener.respond(ssl, 404, "not found") unless Releases.valid?(tag, name)
        tcp.read_timeout = nil
        tcp.write_timeout = 5.minutes
        path = begin
          Releases.fetch(tag, name)
        rescue error
          return Listener.respond(ssl, 502, error.message || "couldn't fetch #{name}")
        end
        File.open(path) do |file|
          ssl << "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: #{file.size}\r\nConnection: close\r\n\r\n"
          IO.copy(file, ssl)
        end
        ssl.flush
      end

      private def control(ssl : OpenSSL::SSL::Socket::Server, tcp : TCPSocket, request : HTTP::Request, fingerprint : String?) : Nil
        host = Remote.host_for_fingerprint(fingerprint)
        return Listener.respond(ssl, 401, "that certificate doesn't belong to a host") unless host
        socket = Listener.upgrade(ssl, request, @control_limit) || return
        tcp.read_timeout = nil
        transport = WebSocketTransport.new(socket)
        transport.peer_fingerprint = fingerprint
        transport.run
        peer = tcp.remote_address.address rescue nil
        Hotdish.db.writer.exec("UPDATE hosts SET connected_from = ? WHERE id = ?", peer, host[0]) if peer
        remote = @registry.remote_for(host[0], host[1])
        Session.new(host[0], host[1], transport, remote, @liveness, @registry).run
      end

      private def stream(ssl : OpenSSL::SSL::Socket::Server, tcp : TCPSocket, request : HTTP::Request, fingerprint : String?, token : String) : Nil
        host = Remote.host_for_fingerprint(fingerprint)
        return Listener.respond(ssl, 401, "that certificate doesn't belong to a host") unless host
        entry = StreamBroker.claim(token, host[0])
        return Listener.respond(ssl, 404, "no stream is waiting on that token") unless entry
        socket = Listener.upgrade(ssl, request, @stream_limit)
        unless socket
          entry.abandon
          return
        end
        tcp.read_timeout = nil
        io = WebSocketIO.new(socket, host[0])
        StreamBroker.track(host[0], io)
        begin
          if entry.deliver(io)
            io.run
          else
            io.close
          end
        ensure
          StreamBroker.untrack(host[0], io)
          io.close
        end
      end

      def self.upgrade(ssl : IO, request : HTTP::Request, max_message : Int32 = CONTROL_MESSAGE_LIMIT) : BoundedWebSocket?
        key = request.headers["Sec-WebSocket-Key"]?
        unless key && request.headers["Upgrade"]?.try(&.downcase) == "websocket"
          respond(ssl, 400, "this endpoint needs a websocket upgrade")
          return nil
        end
        ssl << "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: #{HTTP::WebSocket::Protocol.key_challenge(key)}\r\n\r\n"
        ssl.flush
        socket = BoundedWebSocket.new(ssl)
        socket.max_message = max_message
        socket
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

      def self.reconnecting?(host_id : Int64, liveness : Liveness = @@liveness, registry : SessionRegistry = @@registry) : Bool
        return false unless liveness.state(host_id) == Liveness::State::Online
        !(registry.remote?(host_id).try(&.online?) || false)
      end

      def self.listener : Listener?
        @@listener
      end

      def self.host_for_fingerprint(fingerprint : String?) : {Int64, String}?
        Remote.host_for_fingerprint(fingerprint)
      end

      def self.wire(liveness : Liveness = @@liveness) : Nil
        liveness.on_online = ->(host_id : Int64) { came_online(host_id) }
        liveness.on_offline = ->(host_id : Int64) { went_offline(host_id, liveness) }
        liveness.on_alert = ->(host_id : Int64) { raise_offline_alert(host_id, liveness) }
        liveness.on_resolve = ->(host_id : Int64) { resolve_offline_alert(host_id) }
      end

      def self.host_name(host_id : Int64) : String?
        Hotdish.db.reader.query_one?("SELECT name FROM hosts WHERE id = ?", host_id, as: String)
      end

      def self.came_online(host_id : Int64, registry : SessionRegistry = @@registry) : Nil
        session = registry.get?(host_id)
        return unless session && !session.outdated?
        Hosts.register(session.remote)
        Hotdish.db.writer.exec("UPDATE hosts SET status = 'online' WHERE id = ? AND kind = 'remote' AND status = 'offline'", host_id)
        Events.publish("host:#{host_id}", "status", {status: "online"})
        Remote.announce_vms(host_id, nil)
      end

      def self.went_offline(host_id : Int64, liveness : Liveness = @@liveness, registry : SessionRegistry = @@registry) : Nil
        return if liveness.state(host_id) == Liveness::State::Online
        Hotdish.db.writer.exec("UPDATE hosts SET status = 'offline' WHERE id = ? AND kind = 'remote'", host_id)
        current = Hosts.get?(host_id)
        Hosts.unregister(host_id) if current.is_a?(RemoteHost)
        registry.get?(host_id).try(&.close)
        Events.publish("host:#{host_id}", "status", {status: "offline"})
        Remote.announce_vms(host_id, "host_offline")
        Log.warn { "#{host_name(host_id)} went offline" }
      end

      def self.raise_offline_alert(host_id : Int64, liveness : Liveness = @@liveness) : Nil
        name = host_name(host_id) || return
        Monitoring::Alerts.fire("host_offline", "host:#{name}", "#{name} hasn't checked in for #{Checkins.span_words(liveness.alert_after.call)}.", host_id)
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
        Remote.listener_restart = -> { restart_listener }
        Remote.checkins_changed = -> { apply_checkins }
        Runtime.every(5.seconds, "remote-liveness") { @@liveness.tick }
        Runtime.every(5.minutes, "remote-config-sync") { push_config_all }
      end

      def self.stop : Nil
        @@listener.try(&.close)
        @@listener = nil
      end

      def self.restart_listener : String?
        current = @@listener
        return nil unless current
        host, port = Remote.split_address(Remote.listen_address)
        return nil if current.host == host && current.bind_port == port
        context = TLS.server(PKI.server_cert_path, PKI.server_key_path, PKI.ca_path)
        current.close
        begin
          @@listener = Listener.new(host, port, context, @@registry, @@liveness).start
        rescue error : Socket::Error
          @@listener = Listener.new(current.host, current.bind_port, context, @@registry, @@liveness).start
          raise Error.new("couldn't listen for hosts on #{host}:#{port} (#{error.message}), still listening on #{current.host}:#{current.bind_port}")
        end
        "#{host}:#{port}"
      end

      def self.push_config_all : Nil
        @@registry.sessions.values.each do |session|
          spawn(name: "remote-config-#{session.host_id}") { session.push_config }
        end
      end

      def self.apply_checkins(registry : SessionRegistry = @@registry) : Nil
        sessions = registry.all
        sessions.each(&.wake)
        sessions.each do |session|
          spawn(name: "remote-config-#{session.host_id}") { session.push_config }
        end
      end

      def self.push_config(host_id : Int64) : Nil
        @@registry.get?(host_id).try(&.push_config)
      end

      UPGRADE_WAIT      = 5.minutes
      UPGRADE_BUSY_WAIT = 2.hours

      def self.upgrade_agent(host_id : Int64, actor : Audit::Actor) : Int64
        remote = @@registry.remote?(host_id)
        raise Host::AgentUnavailable.new("that host isn't connected") unless remote && remote.online?
        version = Hotdish::VERSION
        name = remote.name
        Audit.record("host.upgrade_agent", actor, target: "host:#{name}", details: {"version" => version})
        Jobs.enqueue("host.agent_upgrade", host_id: host_id, actor: actor, params: {"version" => version}, subject: Jobs::Subject.host(host_id, name)) do |reporter|
          run_agent_upgrade(host_id, name, version, reporter)
        end
      end

      def self.install_resumers : Nil
        finish = ->(job : Jobs::Job, reporter : Jobs::DatabaseReporter, _outcome : Jobs::Resume::Outcome) { resume_agent_upgrade(job, reporter) }
        Jobs::Resume.register("host.agent_upgrade", Jobs::Resume::Handler.new([] of String, finish))
      end

      def self.resume_agent_upgrade(job : Jobs::Job, reporter : Jobs::Reporter) : Nil
        version = begin
          JSON.parse(job.params)["version"]?.try(&.as_s?)
        rescue JSON::ParseException
          nil
        end
        raise Host::Error.new("this job doesn't record which version to update to") unless version
        run_agent_upgrade(job.host_id, host_name(job.host_id) || "host #{job.host_id}", version, reporter, job.started_at)
      end

      def self.run_agent_upgrade(host_id : Int64, name : String, version : String, reporter : Jobs::Reporter, since : Int64? = nil) : Nil
        started = since || Remote.now
        before = Hotdish.db.reader.query_one?("SELECT agent_version FROM hosts WHERE id = ?", host_id, as: String?)
        if before == version
          reporter.log("#{name} is already on #{version}, nothing to update")
          return
        end
        reporter.phase("downloading #{version} on #{name}")
        reporter.log("#{name} is on #{before || "an unknown version"}, updating it to #{version}")
        reporter.log("#{name} pulls the files from the panel and checks their signatures before it installs anything")
        busy_deadline = Time.instant + UPGRADE_BUSY_WAIT
        said_busy = false
        loop do
          reporter.check_cancelled!
          remote = @@registry.remote?(host_id)
          raise Host::AgentUnavailable.new("#{name} isn't connected") unless remote && remote.online?
          begin
            remote.self_upgrade(version)
            break
          rescue error : Host::Error
            if error.message.to_s.includes?(Protocol::UPGRADE_BUSY)
              reporter.log("#{name} is already installing an update")
              break
            end
            raise error unless error.message.to_s.includes?("still running")
            raise Host::Error.new("#{name} was still busy with other jobs after #{UPGRADE_BUSY_WAIT.total_minutes.to_i} minutes, try again later") if Time.instant > busy_deadline
            unless said_busy
              reporter.log("#{name} is busy with other jobs, waiting for them to finish before it updates: #{error.message}")
              said_busy = true
            end
            sleep 10.seconds
          end
        end
        reporter.log("downloaded and checked. installing now, #{name} restarts the agent and reconnects on its own")
        reporter.phase("waiting for #{name} to come back on #{version}")
        deadline = Time.instant + UPGRADE_WAIT
        loop do
          reporter.check_cancelled!
          current = Hotdish.db.reader.query_one?("SELECT agent_version FROM hosts WHERE id = ?", host_id, as: String?)
          if current == version && @@registry.remote?(host_id).try(&.online?)
            reporter.log("#{name} is back on #{version} and connected")
            return
          end
          failure = Hotdish.db.reader.query_one?(<<-SQL, "agent:#{name}/%", started, as: String)
            SELECT details FROM audit_log WHERE action = 'agent.upgrade.failed' AND actor LIKE ? AND ts >= ? ORDER BY id DESC LIMIT 1
            SQL
          if failure
            reason = (JSON.parse(failure)["error"]?.try(&.as_s?) rescue nil) || "no reason given"
            raise Host::Error.new("the update failed on #{name}: #{reason}")
          end
          break if Time.instant > deadline
          sleep 3.seconds
        end
        raise Host::Error.new("#{name} hasn't come back on #{version} after #{UPGRADE_WAIT.total_minutes.to_i} minutes. On #{name}, run: journalctl -u hotdish -n 50")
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
