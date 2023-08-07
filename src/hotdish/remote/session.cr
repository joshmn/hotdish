require "./remote"
require "./protocol"
require "./transport"
require "./remote_host"
require "./liveness"
require "./event_applier"
require "./agent_config"
require "./hooks"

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

      def forget(host_id : Int64) : Nil
        session, remote = @mutex.synchronize { {@sessions.delete(host_id), @remotes.delete(host_id)} }
        session.try(&.close)
        remote.try(&.disconnect)
      end
    end

    class Session
      HEARTBEAT  = 15.seconds
      DEAD_AFTER = 45

      getter host_id : Int64
      getter host_name : String
      getter transport : Transport
      getter remote : RemoteHost
      getter? outdated : Bool = false

      @last_frame : Int64
      @applier : EventApplier

      def initialize(@host_id : Int64, @host_name : String, @transport : Transport, @remote : RemoteHost, @liveness : Liveness, @registry : SessionRegistry)
        @last_frame = Remote.now
        @applier = EventApplier.new(@host_id, @host_name, @remote)
      end

      def close : Nil
        @transport.close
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
        Hotdish.db.writer.exec("UPDATE hosts SET agent_version = ?, arch = ?, status = 'offline', last_seen_at = CAST(strftime('%s', 'now') AS INTEGER) WHERE id = ?", hello.version, hello.arch, @host_id)
        @transport.send(Protocol::ErrorFrame.new("version_too_old", "agent #{hello.version} is older than #{MIN_AGENT_VERSION}, update it"))
        Log.warn { "#{@host_name} runs #{hello.version}, older than the #{MIN_AGENT_VERSION} the panel needs" }
      end

      private def admit(hello : Protocol::Hello) : Nil
        @registry.claim(self)
        @remote.attach(@transport, hello.version)
        Hosts.register(@remote)
        Hotdish.db.writer.exec("UPDATE hosts SET agent_version = ?, arch = ?, status = 'catching_up', last_seen_at = CAST(strftime('%s', 'now') AS INTEGER), behind_events = ? WHERE id = ?", hello.version, hello.arch, hello.pending_events, @host_id)
        @liveness.seen(@host_id)
        Events.publish("host:#{@host_id}", "status", {status: "catching_up"})
        from_seq = Hotdish.db.reader.query_one("SELECT last_acked_seq FROM hosts WHERE id = ?", @host_id, as: Int64)
        spawn(name: "remote-replay-#{@host_id}") { replay(from_seq) }
      end

      private def replay(from_seq : Int64) : Nil
        @remote.call("replay", Protocol::Params::Replay.new(from_seq: from_seq), Nil)
        @applier.flush_hours
        Hotdish.db.writer.exec("UPDATE hosts SET status = 'online', behind_events = 0 WHERE id = ?", @host_id)
        Events.publish("host:#{@host_id}", "status", {status: "online"})
        Hooks.reconcile_host(@host_id)
        push_config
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

      private def heartbeat : Nil
        until @transport.closed?
          sleep HEARTBEAT
          break if @transport.closed?
          if Remote.now - @last_frame > DEAD_AFTER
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
        @liveness.seen(@host_id) unless outdated?
        case frame
        when Protocol::Response, Protocol::ErrorFrame
          @remote.complete(frame)
        when Protocol::Event
          receive_event(frame)
        when Protocol::Ping
          @transport.send(Protocol::Pong.new(frame.ts))
        when Protocol::Pong
          Hotdish.db.writer.exec("UPDATE hosts SET last_seen_at = CAST(strftime('%s', 'now') AS INTEGER) WHERE id = ?", @host_id)
        end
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
        Hotdish.db.writer.exec("UPDATE hosts SET last_acked_seq = MAX(last_acked_seq, ?), behind_events = MAX(behind_events - 1, 0) WHERE id = ?", event.seq, @host_id)
        @transport.send(Protocol::Ack.new(event.seq))
      end
    end
  end
end
