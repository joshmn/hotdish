require "json"
require "../audit"
require "../host"
require "../runtime"
require "../auth/identity"
require "./realtime"
require "./backend"
require "./cast_writer"
require "./connections"
require "./idle_guard"
require "./recordings"
require "./sink"
require "./liveness"
require "./root_shell"

module Hotdish
  module Realtime
    module HostShell
      MODE = "host"

      def self.supported?(host : Host?) : Bool
        return false unless host
        host.responds_to?(:open_root_shell)
      end

      def self.open(host : Host, cols : Int32, rows : Int32) : Backend
        if host.responds_to?(:open_root_shell)
          host.open_root_shell(cols, rows)
        else
          raise Error.new("#{host.name} can't open a host terminal")
        end
      end

      def self.access(user : Auth::Identity?, same_origin : Bool) : String?
        return "not signed in" unless user
        return "tokens can't open a host terminal" if user.api_token?
        return "two-factor verification required" unless user.totp_verified
        return "sign in again to open a host terminal" unless user.session_id
        return "origin doesn't match the panel" unless same_origin
        nil
      end

      abstract class Opener
        abstract def open(host : Host, cols : Int32, rows : Int32) : Backend
      end

      class DefaultOpener < Opener
        def open(host : Host, cols : Int32, rows : Int32) : Backend
          HostShell.open(host, cols, rows)
        end
      end

      module Tickets
        TTL = 2.minutes

        record Entry, session_id : Int64, host_id : Int64, expires : Time::Span

        @@entries = {} of String => Entry
        @@mutex = Mutex.new

        def self.issue(session_id : Int64, host_id : Int64, clock : Clock = Realtime.clock) : String
          ticket = Random::Secure.urlsafe_base64(24)
          now = clock.call
          @@mutex.synchronize do
            @@entries.reject! { |_key, entry| entry.expires < now }
            @@entries[ticket] = Entry.new(session_id, host_id, now + TTL)
          end
          ticket
        end

        def self.claim(ticket : String, session_id : Int64?, host_id : Int64, clock : Clock = Realtime.clock) : Bool
          return false if ticket.empty? || session_id.nil?
          entry = @@mutex.synchronize { @@entries.delete(ticket) }
          return false unless entry
          entry.session_id == session_id && entry.host_id == host_id && entry.expires >= clock.call
        end

        def self.size : Int32
          @@mutex.synchronize { @@entries.size }
        end

        def self.reset! : Nil
          @@mutex.synchronize { @@entries.clear }
        end
      end

      class Session
        include Connection

        getter web_session_id : Int64?
        getter id : Int64 = 0_i64
        getter? closed : Bool = false

        @backend : Backend? = nil
        @cast : CastWriter? = nil
        @started : Time::Span

        def initialize(@host : Host, @sink : Sink, @actor : Audit::Actor, @web_session_id : Int64?, @opener : Opener, @cols : Int32 = 80, @rows : Int32 = 24, idle_limit : Time::Span = 30.minutes, @clock : Clock = Realtime.clock, @check_interval : Time::Span = Liveness::INTERVAL, @alive : Proc(Bool) = -> { true }, @recording_cap : Int64? = Recordings.max_bytes)
          @cols = @cols.clamp(1, 1000)
          @rows = @rows.clamp(1, 1000)
          @guard = IdleGuard.new(idle_limit, @clock)
          @done = Channel(Nil).new
          @close_flag = Atomic(Bool).new(false)
          @started = @clock.call
        end

        def start : Nil
          row = Recordings.begin_session(@host.name, @actor.name, MODE, true, @host.id)
          @id = row.id
          @cast = open_cast(row)
          Audit.record("host.terminal.open", @actor, target: target, details: {host_id: @host.id, session: @id.to_s})
          Connections.add(self)
          spawn(name: "host-terminal-watchdog") { watch }
          attach(@opener.open(@host, @cols, @rows))
        rescue error : Error | Host::Error | IO::Error
          close(error.message.presence || "couldn't open a shell", CloseCode::ERROR)
        rescue error
          Log.error(exception: error) { "couldn't start a host terminal on #{@host.name}" }
          close("couldn't open a shell", CloseCode::ERROR)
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
          size = RootShell.parse_resize(raw)
          resize(size[0], size[1]) if size
        end

        def resize(cols : Int32, rows : Int32) : Nil
          @cols = cols.clamp(1, 1000)
          @rows = rows.clamp(1, 1000)
          @cast.try(&.resize(@cols, @rows))
          @backend.try do |backend|
            backend.resize(@cols, @rows)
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
          audit_close(reason, (@clock.call - @started).total_seconds.to_i)
          @sink.close(code, reason)
        end

        private def target : String
          "host:#{@host.name}"
        end

        private def open_cast(row : Recordings::Row) : CastWriter?
          path = row.recording_path
          return unless path
          file = File.open(path, "w", perm: 0o600)
          CastWriter.new(file, @cols, @rows, "#{@host.name} root shell", Time.utc.to_unix, @clock, @recording_cap)
        rescue error : IO::Error
          Log.warn { "couldn't open the recording for host #{@host.name}: #{error.message}" }
          nil
        end

        private def finish_recording : Nil
          Recordings.finish(@id) if @id > 0
        rescue error
          Log.error(exception: error) { "couldn't record the end of session #{@id}" }
        end

        private def audit_close(reason : String, duration : Int32) : Nil
          Audit.record("host.terminal.close", @actor, target: target, details: {host_id: @host.id, session: @id.to_s, duration_seconds: duration, reason: reason})
        rescue error
          Log.error(exception: error) { "couldn't audit the host terminal close for #{@host.name}" }
        end

        private def attach(backend : Backend) : Nil
          if closed?
            backend.close
            return
          end
          @backend = backend
          spawn(name: "host-terminal-pump") { pump(backend) }
        end

        private def pump(backend : Backend) : Nil
          buffer = Bytes.new(8192)
          loop do
            count = backend.read(buffer)
            break if count <= 0
            chunk = buffer[0, count]
            @cast.try(&.output(chunk))
            @sink.binary(chunk.dup)
          end
          ended(backend)
        rescue IO::Error
          close("connection lost", CloseCode::ERROR)
        rescue error
          Log.error(exception: error) { "host terminal pump died for #{@host.name}" }
          close("terminal stopped working", CloseCode::ERROR)
        end

        private def ended(backend : Backend) : Nil
          return if closed? || !@backend.same?(backend)
          code = backend.exit_code
          if code && code != 0
            close("the shell exited with code #{code}")
          else
            close("session ended")
          end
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
