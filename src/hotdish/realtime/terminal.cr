require "json"
require "../audit"
require "../host"
require "../runtime"
require "./realtime"
require "./backend"
require "./cast_writer"
require "./connections"
require "./fallback"
require "./idle_guard"
require "./recordings"
require "./sink"
require "./liveness"

module Hotdish
  module Realtime
    module Terminal
      enum Mode
        Ssh
        Serial

        def self.parse(value : String?) : Mode
          value == "serial" ? Serial : Ssh
        end

        def label : String
          to_s.downcase
        end
      end

      SSH_USERNAME = /\A[a-z_][a-z0-9_-]{0,31}\z/

      def self.close_for_session(session_id : Int64, reason : String = "signed out") : Int32
        Connections.close_for_session(session_id, reason)
      end

      def self.ssh_argv(target : Target, identity : String, known_hosts : String) : Array(String)
        ip = target.tailscale_ip
        raise Error.new("this VM has no Tailscale address") unless ip
        raise Error.new("that isn't a valid SSH username") unless SSH_USERNAME.matches?(target.username)
        raise Error.new("the Tailscale address for this VM isn't valid") unless ::Socket::IPAddress.valid?(ip)
        [
          "ssh", "-tt",
          "-F", "/dev/null",
          "-i", identity,
          "-o", "StrictHostKeyChecking=accept-new",
          "-o", "UserKnownHostsFile=#{known_hosts}",
          "-o", "ConnectTimeout=8",
          "-o", "ServerAliveInterval=15",
          "-o", "IdentitiesOnly=yes",
          "-o", "BatchMode=yes",
          "-o", "HostKeyAlias=hotdish-#{(target.uuid || target.vm_name).gsub(/[^A-Za-z0-9._-]/, "_")}",
          "#{target.username}@#{ip}",
        ]
      end

      abstract class Spawner
        abstract def ssh(target : Target, cols : Int32, rows : Int32) : Backend
        abstract def serial(target : Target) : Backend
      end

      class DefaultSpawner < Spawner
        def initialize(@identity : String, @known_hosts : String)
        end

        def ssh(target : Target, cols : Int32, rows : Int32) : Backend
          argv = Terminal.ssh_argv(target, @identity, @known_hosts)
          PtyBackend.new(Pty.spawn(argv, {"TERM" => "xterm-256color"}, cols, rows))
        end

        def serial(target : Target) : Backend
          IOBackend.new(target.host.open_serial(target.vm_name))
        end
      end

      class Session
        include Connection

        getter web_session_id : Int64?
        getter mode : Mode
        getter id : Int64 = 0_i64
        getter? closed : Bool = false

        @backend : Backend? = nil
        @cast : CastWriter? = nil
        @started : Time::Span

        def initialize(@target : Target, @mode : Mode, @sink : Sink, @actor : Audit::Actor, @web_session_id : Int64?, @spawner : Spawner, @cols : Int32 = 80, @rows : Int32 = 24, idle_limit : Time::Span = 30.minutes, @clock : Clock = Realtime.clock, @check_interval : Time::Span = Liveness::INTERVAL, @alive : Proc(Bool) = -> { true }, @recording_cap : Int64? = Recordings.max_bytes)
          @guard = IdleGuard.new(idle_limit, @clock)
          @done = Channel(Nil).new
          @close_flag = Atomic(Bool).new(false)
          @started = @clock.call
        end

        def start : Nil
          row = Recordings.begin_session(@target.vm_name, @actor.name, @mode.label, true)
          @id = row.id
          @cast = open_cast(row)
          Audit.record("terminal.open", @actor, target: @target.vm_name, details: {mode: @mode.label, session: @id.to_s})
          Connections.add(self)
          spawn(name: "terminal-watchdog") { watch }
          begin_backend
        rescue error
          Log.error(exception: error) { "couldn't start a terminal session for #{@target.vm_name}" }
          close("couldn't start the session", CloseCode::ERROR)
        end

        def input(bytes : Bytes) : Nil
          return if closed?
          @guard.touch
          @backend.try do |backend|
            backend.write(bytes)
          rescue IO::Error
            nil
          end
        end

        def control(raw : String) : Nil
          return if closed?
          message = JSON.parse(raw).as_h
          case message["type"]?.try(&.as_s?)
          when "resize"
            cols = message["cols"]?.try(&.as_i?)
            rows = message["rows"]?.try(&.as_i?)
            resize(cols, rows) if cols && rows
          end
        rescue JSON::ParseException | TypeCastError
          nil
        end

        def resize(cols : Int32, rows : Int32) : Nil
          cols = cols.clamp(1, 1000)
          rows = rows.clamp(1, 1000)
          @cols = cols
          @rows = rows
          @cast.try(&.resize(cols, rows))
          @backend.try do |backend|
            backend.resize(cols, rows)
          rescue IO::Error
            nil
          end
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
          backend = @backend
          @backend = nil
          backend.try(&.close)
          @cast.try(&.close)
          finish_recording
          duration = (@clock.call - @started).total_seconds.to_i
          audit_close(reason, duration)
          @sink.close(code, reason)
        end

        private def open_cast(row : Recordings::Row) : CastWriter?
          path = row.recording_path
          return unless path
          file = File.open(path, "w", perm: 0o600)
          CastWriter.new(file, @cols, @rows, "#{@target.vm_name} #{@mode.label}", Time.utc.to_unix, @clock, @recording_cap)
        rescue error : IO::Error
          Log.warn { "couldn't open the recording for #{@target.vm_name}: #{error.message}" }
          nil
        end

        private def finish_recording : Nil
          Recordings.finish(@id) if @id > 0
        rescue error
          Log.error(exception: error) { "couldn't record the end of session #{@id}" }
        end

        private def audit_close(reason : String, duration : Int32) : Nil
          Audit.record("terminal.close", @actor, target: @target.vm_name, details: {mode: @mode.label, session: @id.to_s, duration_seconds: duration, reason: reason})
        rescue error
          Log.error(exception: error) { "couldn't audit the terminal close for #{@target.vm_name}" }
        end

        private def begin_backend : Nil
          if @mode.ssh?
            if @target.tailscale_ip
              launch_ssh
            else
              switch_to_serial("this VM has no Tailscale address")
            end
          else
            launch_serial
          end
        end

        private def launch_ssh : Nil
          attach(@spawner.ssh(@target, @cols, @rows))
        rescue error : Error | Host::Error | IO::Error
          switch_to_serial("couldn't start ssh: #{error.message}")
        end

        private def launch_serial : Nil
          attach(@spawner.serial(@target))
        rescue error : Error | Host::Error | IO::Error
          close("couldn't open the serial console: #{error.message}", CloseCode::ERROR)
        end

        private def switch_to_serial(reason : String) : Nil
          return if closed?
          @mode = Mode::Serial
          Recordings.set_mode(@id, @mode.label)
          @sink.text({type: "mode", mode: "serial", reason: reason}.to_json)
          launch_serial
        end

        private def attach(backend : Backend) : Nil
          if closed?
            backend.close
            return
          end
          @backend = backend
          spawn(name: "terminal-pump") { pump(backend) }
        end

        private def pump(backend : Backend) : Nil
          buffer = Bytes.new(8192)
          began = @clock.call
          head = IO::Memory.new
          loop do
            count = backend.read(buffer)
            break if count <= 0
            chunk = buffer[0, count]
            head.write(chunk) if head.size < 4096 && @clock.call - began < Fallback::WINDOW
            @cast.try(&.output(chunk))
            @sink.binary(chunk.dup)
          end
          ended(backend, @clock.call - began, String.new(head.to_slice).scrub)
        rescue IO::Error
          close("connection lost", CloseCode::ERROR)
        rescue error
          Log.error(exception: error) { "terminal pump died for #{@target.vm_name}" }
          close("terminal stopped working", CloseCode::ERROR)
        end

        private def ended(backend : Backend, elapsed : Time::Span, output : String) : Nil
          return if closed? || !@backend.same?(backend)
          code = backend.exit_code
          if @mode.ssh?
            reason = Fallback.decide(code, elapsed, output)
            if reason
              backend.close
              switch_to_serial(reason)
              return
            end
          end
          close("session ended")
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
