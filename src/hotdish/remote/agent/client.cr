require "../remote"
require "../protocol"
require "../transport"
require "./event_store"
require "./connector"
require "./dispatcher"
require "./watch"
require "./stream_pump"
require "./renewer"

module Hotdish
  module Remote
    module Agent
      class Backoff
        MIN = 1.0
        MAX = 5.0

        def initialize(@random : Proc(Float64) = -> { Random.rand })
          @attempt = 0
        end

        def next : Time::Span
          base = {MIN * (2 ** @attempt), MAX}.min
          @attempt += 1 if base < MAX
          {base * (0.5 + @random.call), MAX}.min.seconds
        end

        def reset : Nil
          @attempt = 0
        end
      end

      class Client
        BEFORE_SYNC_TIMEOUT = Checkins.missed_after(Checkins::HEARTBEAT_MAX)
        RECEIVE_POLL        = 1.second
        PAGE                = 200

        getter events : EventStore
        getter commands : CommandStore
        getter configs : ConfigStore
        getter watch : Watch
        getter dispatcher : Dispatcher
        getter pump : StreamPump
        getter? outdated : Bool = false

        @transport : Transport? = nil
        @replaying = false
        @mutex = Mutex.new
        @replay_lock = Mutex.new
        @replay_runs = 0
        @waiting = {} of String => Channel(Protocol::Frame)
        @renew_checked_at = 0_i64
        @synced = Atomic(Bool).new(false)
        property? renew_enabled : Bool = true

        def initialize(@host : Host, @link : Link, @events : EventStore, @commands : CommandStore, @configs : ConfigStore, @watch : Watch, @connector : Connector, @version : String = Hotdish::VERSION)
          @dispatcher = Dispatcher.new(@host, ->(event : Protocol::JobEvent) { emit_live("job", event) }, ->(event : Protocol::JobEvent) { emit("job", event) })
          @pump = StreamPump.new(@host, @connector)
          @dispatcher.replay = ->(from_seq : Int64) { replay(from_seq) }
          @dispatcher.config_sync = ->(config : AgentConfig) { synced(config) }
          @dispatcher.call_status = ->(id : String) { @commands.state(id) }
          @dispatcher.open_stream = ->(stream : Protocol::Params::StreamOpen) { @pump.open(stream[:kind], stream[:vm], stream[:token], stream[:cols], stream[:rows]) }
        end

        def synced(config : AgentConfig) : Nil
          @configs.save(config)
          @synced.set(true)
        end

        def receive_timeout : Time::Span
          return BEFORE_SYNC_TIMEOUT unless @synced.get
          heartbeat = @configs.load.try(&.heartbeat_seconds) || Checkins::HEARTBEAT_DEFAULT
          Checkins.missed_after(heartbeat)
        end

        def sample_interval : Time::Span
          @configs.load.try(&.sample) || Checkins::SAMPLE_DEFAULT.seconds
        end

        def connected? : Bool
          @mutex.synchronize { @transport.try { |transport| !transport.closed? } || false }
        end

        def emit(kind : String, payload) : Int64
          json = payload.to_json
          @mutex.synchronize do
            seq = @events.insert(kind, json)
            unless @replaying
              @transport.try do |transport|
                begin
                  transport.send(Protocol::Event.new(seq, kind, JSON.parse(json), "ev-#{seq}"))
                rescue Transport::Closed
                end
              end
            end
            seq
          end
        end

        def emit_live(kind : String, payload) : Nil
          transport = @mutex.synchronize { @transport }
          return unless transport
          transport.send(Protocol::Event.new(0_i64, kind, JSON.parse(payload.to_json), "live"))
        rescue Transport::Closed
        end

        def run : Nil
          backoff = Backoff.new
          until Runtime.stopping?
            started = Time.instant
            begin
              transport = @connector.control
              serve(transport)
            rescue error
              Log.warn { "lost the connection to the panel: #{error.message}" }
            end
            @watch.disconnected! if @watch.connected?
            backoff.reset if Time.instant - started > 10.seconds
            sleep backoff.next
          end
        end

        def serve(transport : Transport) : Nil
          @mutex.synchronize do
            @transport = transport
            @replaying = true
          end
          @synced.set(false)
          transport.send(Protocol::Hello.new(@version, @link.host_id, @link.host_name, @events.last_acked_seq, @host.arch, @events.pending_count, @events.epoch, checkins: true, build: Hotdish::BUILD))
          @watch.connected!
          check_renewal
          heard = Time.instant
          loop do
            text = begin
              transport.receive(RECEIVE_POLL)
            rescue Transport::Timeout
              raise Transport::Timeout.new("receive timed out") if Time.instant - heard >= receive_timeout
              next
            end
            break unless text
            heard = Time.instant
            frame = begin
              Protocol.parse(text)
            rescue ProtocolError
              next
            end
            handle(transport, frame)
          end
        rescue Transport::Timeout
          Log.warn { "heard nothing from the panel for too long, reconnecting" }
        rescue Transport::Closed
        ensure
          @mutex.synchronize do
            @transport = nil if @transport.same?(transport)
            @replaying = false
          end
          transport.close
        end

        private def handle(transport : Transport, frame : Protocol::Frame) : Nil
          case frame
          when Protocol::Request
            spawn(name: "remote-request") { respond(frame) }
          when Protocol::Ack
            @events.acknowledge(frame.seq)
          when Protocol::Response
            deliver(frame)
          when Protocol::Ping
            @watch.connected!
            check_renewal if Remote.now - @renew_checked_at >= Renewer::CHECK_EVERY
            transport.send(Protocol::Pong.new(frame.ts))
          when Protocol::ErrorFrame
            if frame.id
              deliver(frame)
            elsif frame.code == "version_too_old"
              @outdated = true
              Log.warn { "the panel turned this agent away: #{frame.message}" }
            else
              Log.warn { "the panel sent an error frame: #{frame.message}" }
            end
          end
        end

        private def deliver(frame : Protocol::Response | Protocol::ErrorFrame) : Nil
          id = frame.id || return
          waiter = @mutex.synchronize { @waiting[id]? }
          return unless waiter
          select
          when waiter.send(frame)
          else
          end
        end

        def ask(method : String, params, timeout : Time::Span = 30.seconds) : JSON::Any
          request = Protocol.request(method, params)
          waiter = Channel(Protocol::Frame).new(1)
          transport = @mutex.synchronize do
            connection = @transport || raise Error.new("this agent isn't connected to the panel")
            @waiting[request.id] = waiter
            connection
          end
          begin
            transport.send(request)
            select
            when frame = waiter.receive
              case frame
              when Protocol::Response   then frame.result
              when Protocol::ErrorFrame then raise Error.new(frame.message)
              else                           raise Error.new("the panel sent something unexpected back for #{method}")
              end
            when timeout(timeout)
              raise Error.new("the panel didn't answer #{method} in time")
            end
          ensure
            @mutex.synchronize { @waiting.delete(request.id) }
          end
        end

        def check_renewal : Nil
          return unless renew_enabled?
          @renew_checked_at = Remote.now
          spawn(name: "remote-agent-renew") do
            begin
              renewed = Renewer.renew(->(csr : String) { ask("renew", {csr: csr})["certificate"].as_s })
              @mutex.synchronize { @transport }.try(&.close) if renewed
            rescue error
              Log.warn { "couldn't renew the agent certificate: #{error.message}" }
            end
          end
        end

        def respond(request : Protocol::Request) : Nil
          stored = Protocol.idempotent_store?(request.method)
          if stored
            case @commands.claim(request.id)
            when :done
              cached = @commands.stored(request.id)
              send_text(cached || Protocol::ErrorFrame.new("error", "the agent saved an answer for this command but can't read it back", request.id).to_json)
              return
            when :pending
              return
            end
          end
          text = @dispatcher.handle(request).to_json
          @commands.finish(request.id, text, CommandStore.secret?(request.method)) if stored
          send_text(text)
        end

        private def send_text(text : String) : Nil
          transport = @mutex.synchronize { @transport }
          transport.try(&.send(text))
        rescue Transport::Closed
        end

        def replay(from_seq : Int64) : Nil
          seen = @replay_runs
          @replay_lock.synchronize do
            return if @replay_runs != seen
            begin
              run_replay
            ensure
              @replay_runs += 1
            end
          end
        end

        private def run_replay : Nil
          transport = @mutex.synchronize do
            @replaying = true
            @transport
          end
          return unless transport
          snapshot = @events.max_seq
          send_pages(transport) { |last| @events.important(last, snapshot, PAGE) }
          send_pages(transport) { |last| @events.metrics(last, snapshot, PAGE) }
          last = snapshot
          loop do
            rows = @mutex.synchronize do
              page = @events.newer(last, PAGE)
              @replaying = false if page.empty?
              page
            end
            break if rows.empty?
            rows.each { |row| transport.send(row.event) }
            last = rows.last.seq
          end
        rescue Transport::Closed
          @mutex.synchronize { @replaying = false }
        end

        private def send_pages(transport : Transport, & : Int64 -> Array(EventStore::Row)) : Nil
          last = 0_i64
          loop do
            rows = yield last
            break if rows.empty?
            rows.each { |row| transport.send(row.event) }
            last = rows.last.seq
          end
        end
      end
    end
  end
end
