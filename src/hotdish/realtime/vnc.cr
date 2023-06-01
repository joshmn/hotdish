require "../atomic_flag"
require "../audit"
require "../host"
require "../runtime"
require "./realtime"
require "./backend"
require "./connections"
require "./idle_guard"
require "./recordings"
require "./sink"
require "./liveness"
require "./rfb_tracker"

module Hotdish
  module Realtime
    module Vnc
      alias Opener = Proc(IO)

      class Session
        include Connection

        getter web_session_id : Int64?
        getter id : Int64 = 0_i64
        getter? closed : Bool = false

        @upstream : IO? = nil
        @started : Time::Span

        def initialize(@vm_name : String, @opener : Opener, @sink : Sink, @actor : Audit::Actor, @web_session_id : Int64?, idle_limit : Time::Span = 30.minutes, @clock : Clock = Realtime.clock, @check_interval : Time::Span = Liveness::INTERVAL, @alive : Proc(Bool) = ->{ true })
          @guard = IdleGuard.new(idle_limit, @clock)
          @tracker = RfbClientTracker.new
          @done = Channel(Nil).new
          @close_flag = AtomicFlag.new(false)
          @started = @clock.call
        end

        def start : Nil
          upstream = open_upstream
          return unless upstream
          begin
            @upstream = upstream
            @id = Recordings.begin_session(@vm_name, @actor.name, "vnc", false).id
            Audit.record("vnc.open", @actor, target: @vm_name, details: {mode: "vnc", session: @id.to_s})
            Connections.add(self)
            spawn(name: "vnc-pump") { pump(upstream) }
            spawn(name: "vnc-watchdog") { watch }
          rescue error
            Log.error(exception: error) { "couldn't start a vnc session for #{@vm_name}" }
            close("couldn't start the session", CloseCode::ERROR)
          end
        end

        def input(bytes : Bytes) : Nil
          return if closed?
          @guard.touch if @tracker.feed(bytes)
          upstream = @upstream
          return unless upstream
          upstream.write(bytes)
          upstream.flush
        rescue IO::Error
          close("the VM closed its console", CloseCode::ERROR)
        end

        def check_idle : Bool
          return false unless @guard.expired?
          close("idle too long")
          true
        end

        def tick : Nil
          return if closed?
          return shutdown("signed out") unless @alive.call
          check_idle
        end

        def shutdown(reason : String) : Nil
          close(reason, CloseCode::GOING_AWAY)
        end

        def close(reason : String, code : Int32 = CloseCode::NORMAL) : Nil
          return unless @close_flag.compare_and_set(false, true).last
          @closed = true
          Connections.remove(self)
          @done.close
          upstream = @upstream
          @upstream = nil
          begin
            upstream.try(&.close)
          rescue IO::Error
            nil
          end
          Recordings.finish(@id) if @id > 0
          duration = (@clock.call - @started).total_seconds.to_i
          begin
            Audit.record("vnc.close", @actor, target: @vm_name, details: {mode: "vnc", session: @id.to_s, duration_seconds: duration, reason: reason})
          rescue error
            Log.error(exception: error) { "couldn't audit the vnc close for #{@vm_name}" }
          end
          @sink.close(code, reason)
        end

        private def open_upstream : IO?
          @opener.call
        rescue error
          Log.warn { "couldn't open vnc for #{@vm_name}: #{error.message}" }
          @close_flag.set(true)
          @closed = true
          @sink.close(CloseCode::ERROR, "couldn't open the console: #{error.message}")
          nil
        end

        private def pump(upstream : IO) : Nil
          buffer = Bytes.new(16384)
          loop do
            count = upstream.read(buffer)
            break if count <= 0
            @sink.binary(buffer[0, count].dup)
          end
          close("console session ended")
        rescue IO::Error
          close("lost the connection to the console", CloseCode::ERROR)
        end

        private def watch : Nil
          loop do
            select
            when @done.receive?
              break
            when timeout(@check_interval)
              break if Runtime.stopping?
              tick
            end
          end
        end
      end
    end
  end
end
