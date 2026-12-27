require "./remote"
require "./protocol"
require "./transport"
require "./remote_host"
require "./liveness"
require "./event_applier"
require "./agent_config"
require "./hooks"
require "./stream_broker"
require "../monitoring/custom"

module Hotdish
  module Remote
    class SessionRegistry
      getter sessions = {} of Int64 => Session
      getter remotes = {} of Int64 => RemoteHost
      @mutex = Mutex.new

      def remote_for(host_id : Int64, name : String) : RemoteHost
        @mutex.synchronize { @remotes[host_id] ||= RemoteHost.new(host_id, name) }
      end

      def claim(session : Session) : Nil
        previous = @mutex.synchronize do
          old = @sessions[session.host_id]?
          @sessions[session.host_id] = session
          old
        end
        previous.try { |old| old.close unless old.same?(session) }
      end

      def release(session : Session) : Nil
        @mutex.synchronize { @sessions.delete(session.host_id) if @sessions[session.host_id]?.same?(session) }
      end

      def get?(host_id : Int64) : Session?
        @mutex.synchronize { @sessions[host_id]? }
      end

      def remote?(host_id : Int64) : RemoteHost?
        @mutex.synchronize { @remotes[host_id]? }
      end

      def all : Array(Session)
        @mutex.synchronize { @sessions.values }
      end

      def forget(host_id : Int64) : Nil
        session, remote = @mutex.synchronize { {@sessions.delete(host_id), @remotes.delete(host_id)} }
        remote.try(&.disconnect)
        session.try(&.close)
        StreamBroker.close_host(host_id)
        EventApplier.forget_host(host_id)
      end
    end

    class Session
      LEGACY_HEARTBEAT = Checkins::HEARTBEAT_DEFAULT.seconds

      getter host_id : Int64
      getter host_name : String
      getter transport : Transport
      getter remote : RemoteHost
      getter? outdated : Bool = false
      getter? follows_checkins : Bool = false

      @last_frame : Int64
      @applier : EventApplier
      @wake = Channel(Nil).new(1)

      def initialize(@host_id : Int64, @host_name : String, @transport : Transport, @remote : RemoteHost, @liveness : Liveness, @registry : SessionRegistry)
        @last_frame = Remote.now
        @applier = EventApplier.new(@host_id, @host_name, @remote)
        @fingerprint = @transport.peer_fingerprint
      end

      def close : Nil
        @transport.close
      end

      def wake : Nil
        select
        when @wake.send(nil)
        else
        end
      end

      def run : Nil
        hello = read_hello
        return unless hello
        unless hello.host_id == @host_id
          @transport.send(Protocol::ErrorFrame.new("bad_hello", "the host id in hello doesn't match the certificate"))
          @transport.close
          return
        end
        @remote.arch = hello.arch
        @follows_checkins = hello.checkins
        if Remote.version_at_least?(hello.version)
          admit(hello)
        else
          quarantine(hello)
        end
        spawn(name: "remote-heartbeat-#{@host_id}") { heartbeat }
        receive_loop
      rescue Transport::Closed
      ensure
        @remote.detach(@transport)
        @registry.release(self)
      end

      private def read_hello : Protocol::Hello?
        text = @transport.receive(10.seconds)
        return nil unless text
        frame = Protocol.parse(text)
        return frame if frame.is_a?(Protocol::Hello)
        @transport.send(Protocol::ErrorFrame.new("bad_hello", "the first frame has to be hello"))
        @transport.close
        nil
      rescue Transport::Timeout | ProtocolError
        @transport.close
        nil
      end

      private def quarantine(hello : Protocol::Hello) : Nil
        @registry.claim(self)
        @outdated = true
        @remote.attach(@transport, hello.version)
        Hotdish.db.writer.exec("UPDATE hosts SET agent_version = ?, agent_build = ?, arch = ?, status = 'offline', outdated = 1, last_seen_at = unixepoch() WHERE id = ?", hello.version, hello.build.presence, hello.arch, @host_id)
        @liveness.seen(@host_id)
        @transport.send(Protocol::ErrorFrame.new("version_too_old", "agent #{hello.version} is older than #{MIN_AGENT_VERSION}, update it"))
        Log.warn { "#{@host_name} runs #{hello.version}, older than the #{MIN_AGENT_VERSION} the panel needs" }
      end

      private def admit(hello : Protocol::Hello) : Nil
        @registry.claim(self)
        @remote.attach(@transport, hello.version)
        @remote.given_up = -> { @liveness.state(@host_id) == Liveness::State::Alerted }
        restart_dedupe(hello)
        Hotdish.db.writer.exec("UPDATE hosts SET outdated = 0, cert_fingerprint_previous = CASE WHEN cert_fingerprint = ? THEN NULL ELSE cert_fingerprint_previous END WHERE id = ?", @fingerprint, @host_id)
        Hosts.register(@remote)
        Monitoring::Sampler.forget_hardware(@host_id)
        @liveness.seen(@host_id)
        Hotdish.db.writer.exec("UPDATE hosts SET agent_version = ?, agent_build = ?, arch = ?, status = 'catching_up', last_seen_at = unixepoch(), behind_events = ? WHERE id = ?", hello.version, hello.build.presence, hello.arch, hello.pending_events, @host_id)
        Events.publish("host:#{@host_id}", "status", {status: "catching_up"})
        spawn(name: "remote-replay-#{@host_id}") { replay }
      end

      private def restart_dedupe(hello : Protocol::Hello) : Nil
        return if hello.epoch.empty?
        stored = Hotdish.db.reader.query_one?("SELECT agent_epoch FROM hosts WHERE id = ?", @host_id, as: String?)
        return if stored == hello.epoch
        EventApplier.forget_host(@host_id)
        Hotdish.db.writer.exec("UPDATE hosts SET agent_epoch = ? WHERE id = ?", hello.epoch, @host_id)
      end

      private def replay : Nil
        @remote.call("replay", Protocol::Params::Replay.new(from_seq: 0_i64), Nil)
        @applier.flush_hours
        Hotdish.db.writer.exec("UPDATE hosts SET status = 'online', behind_events = 0 WHERE id = ?", @host_id)
        Events.publish("host:#{@host_id}", "status", {status: "online"})
        Remote.announce_vms(@host_id, nil)
        Hooks.reconcile_host.call(@host_id)
        push_config
        Hooks.host_connected.call(@host_id)
      rescue error : Host::Error
        Log.warn { "replay from #{@host_name} failed: #{error.message}" }
      rescue error
        Log.error(exception: error) { "replay from #{@host_name} crashed" }
      end

      def push_config : Nil
        return if outdated?
        @remote.config_sync(ConfigBuilder.build(@host_id))
      rescue error : Host::Error
        Log.warn { "config sync to #{@host_name} failed: #{error.message}" }
      end

      def heartbeat_interval : Time::Span
        interval = Checkins.heartbeat
        follows_checkins? ? interval : {interval, LEGACY_HEARTBEAT}.min
      end

      private def credentials_valid? : Bool
        fingerprint = @fingerprint
        return true unless fingerprint
        Remote.host_for_fingerprint(fingerprint).try(&.first) == @host_id
      end

      private def heartbeat : Nil
        until @transport.closed?
          select
          when @wake.receive
          when timeout(heartbeat_interval)
          end
          break if @transport.closed?
          unless credentials_valid?
            Log.warn { "#{@host_name} no longer has a valid certificate, closing its connection" }
            @transport.close
            break
          end
          if Remote.now - @last_frame > Checkins.dead_after
            Log.warn { "#{@host_name} went quiet, closing its connection" }
            @transport.close
            break
          end
          begin
            @transport.send(Protocol::Ping.new)
            @applier.flush_hours
          rescue Transport::Closed
            break
          end
        end
      end

      private def receive_loop : Nil
        while (text = @transport.receive)
          @last_frame = Remote.now
          begin
            handle(Protocol.parse(text))
          rescue error : ProtocolError
            Log.warn { "couldn't read a frame from #{@host_name}: #{error.message}" }
          end
        end
      end

      private def handle(frame : Protocol::Frame) : Nil
        @liveness.seen(@host_id)
        case frame
        when Protocol::Response, Protocol::ErrorFrame
          @remote.complete(frame)
        when Protocol::Event
          receive_event(frame)
        when Protocol::Request
          spawn(name: "remote-agent-request") { answer(frame) }
        when Protocol::Ping
          @transport.send(Protocol::Pong.new(frame.ts))
        when Protocol::Pong
          Hotdish.db.writer.exec("UPDATE hosts SET last_seen_at = unixepoch() WHERE id = ?", @host_id)
        end
      end

      private def answer(request : Protocol::Request) : Nil
        return @transport.send(Protocol::ErrorFrame.new("refused", "this agent is too old for the panel, update it", request.id)) if outdated?
        case request.method
        when "renew" then renew(request)
        when "report_metrics"
          result = report_metrics(request.params)
          @transport.send(Protocol::Response.new(request.id, JSON.parse({status: result.status, message: result.message}.to_json)))
        else @transport.send(Protocol::ErrorFrame.new("unknown_method", "unknown method #{request.method}", request.id))
        end
      rescue Transport::Closed
      rescue error
        Log.warn { "#{request.method} from #{@host_name} failed: #{error.message}" }
        @transport.send(Protocol::ErrorFrame.new("error", "the panel couldn't handle #{request.method}", request.id)) rescue nil
      end

      private def report_metrics(params : JSON::Any) : Monitoring::Custom::Result
        fields = params.as_h?
        secret = fields.try(&.["key"]?).try(&.as_s?)
        key = secret.try { |raw| Monitoring::Custom.authenticate(raw) }
        return Monitoring::Custom::Result.new(401, "Invalid reporting key.") unless key
        unless Monitoring::Custom.relay_owner?(key, @host_id)
          return Monitoring::Custom::Result.new(403, "That key belongs to another host.")
        end
        text = fields.try(&.["body"]?).try(&.as_s?) || ""
        if text.bytesize > key.kib * 1024
          return Monitoring::Custom.reject(key, 413, "Report exceeds the size limit.", via: "Agent relay")
        end
        report = begin
          JSON.parse(text).as_h?
        rescue JSON::ParseException
          nil
        end
        return Monitoring::Custom.reject(key, 400, "Send a JSON object.", via: "Agent relay") unless report
        Monitoring::Custom.ingest(key, report, text.bytesize.to_i64, via: "Agent relay", relay_host_id: @host_id)
      end

      private def renew(request : Protocol::Request) : Nil
        csr = Protocol::Params::Renew.from_json(request.params.to_json)[:csr]
        certificate = PKI.sign_agent_csr(csr)
        fingerprint = PKI.fingerprint(certificate)
        Hotdish.db.writer.exec("UPDATE hosts SET cert_fingerprint_previous = cert_fingerprint, cert_fingerprint = ?, cert_not_after = ? WHERE id = ?", fingerprint, PKI.not_after(certificate), @host_id)
        Audit.record("host.renew", Audit::Actor.new("agent:#{@host_name}"), target: "host:#{@host_name}", details: {"fingerprint" => fingerprint})
        @transport.send(Protocol::Response.new(request.id, JSON.parse({certificate: certificate}.to_json)))
      end

      private def receive_event(event : Protocol::Event) : Nil
        return if outdated?
        acknowledge = true
        begin
          @applier.apply(event)
        rescue error : JSON::SerializableError | JSON::ParseException
          Log.warn { "dropping a #{event.kind} event from #{@host_name} that the panel can't read: #{error.message}" }
        rescue error
          Log.error(exception: error) { "couldn't apply #{event.kind} event #{event.seq} from #{@host_name}" }
          acknowledge = false
        end
        return if event.live? || !acknowledge
        Hotdish.db.writer.exec("UPDATE hosts SET behind_events = MAX(behind_events - 1, 0) WHERE id = ?", @host_id)
        @transport.send(Protocol::Ack.new(event.seq))
      end
    end
  end
end
