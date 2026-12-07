require "base64"
require "../host"
require "../runtime"
require "../jobs/reporter"
require "./virsh"
require "./parsers/qemu_agent"

module Hotdish
  class LocalHost < Host
    class GuestAgent
      CHUNK_BYTES  = 32 * 1024
      COMMAND_WAIT = 15
      PING_WAIT    =  5
      CALL_TIMEOUT = 60.seconds
      PING_TIMEOUT = Virsh::QUICK

      property poll_interval : Time::Span = 500.milliseconds
      property max_poll_interval : Time::Span = 2.seconds

      def ping(name : String) : Bool
        result = Virsh.agent_command(name, Parsers::QemuAgent.command("guest-ping"), PING_WAIT, timeout: PING_TIMEOUT)
        return false unless result.success?
        Parsers::QemuAgent.reply(result.stdout)
        true
      rescue Parsers::QemuAgent::Error
        false
      end

      def filesystems(name : String) : Array(HostTypes::GuestFilesystem)?
        result = Virsh.agent_command(name, Parsers::QemuAgent.command("guest-get-fsinfo"), PING_WAIT, timeout: PING_TIMEOUT)
        raise Host::AgentUnavailable.new("the guest agent on #{name} isn't answering: #{result.stderr.strip}") unless result.success?
        begin
          Parsers::GuestFs.parse(Parsers::QemuAgent.reply(result.stdout))
        rescue Parsers::QemuAgent::Error
          nil
        end
      end

      def exec(name : String, argv : Array(String), input : String? = nil, timeout : Time::Span = 60.seconds, redact : Enumerable(String) = [] of String, reporter : Jobs::Reporter? = nil) : HostTypes::ExecResult
        raise Host::Error.new("exec needs a command to run") if argv.empty?
        secrets = redact.to_a
        encoded = input ? Base64.strict_encode(input) : nil
        secrets << encoded if encoded && !encoded.empty?
        pid = start(name, argv, encoded, secrets)
        await(name, pid, timeout, secrets, reporter)
      end

      def write_file(name : String, path : String, content : String, mode : Int32 = 0o644) : Nil
        handle = open_file(name, path)
        close_file(name, handle)
        chmod(name, path, mode)
        handle = open_file(name, path)
        begin
          bytes = content.to_slice
          offset = 0
          while offset < bytes.size
            chunk = bytes[offset, Math.min(CHUNK_BYTES, bytes.size - offset)]
            encoded = Base64.strict_encode(chunk)
            command = Parsers::QemuAgent.command("guest-file-write") do |json|
              json.field "handle", handle
              json.field "buf-b64", encoded
            end
            call(name, command, [encoded])
            offset += chunk.size
          end
        ensure
          close_file(name, handle)
        end
      end

      def set_user_password(name : String, user : String, password_hash : String) : Nil
        encoded = Base64.strict_encode(password_hash)
        command = Parsers::QemuAgent.command("guest-set-user-password") do |json|
          json.field "username", user
          json.field "password", encoded
          json.field "crypted", true
        end
        Parsers::QemuAgent.reply(call(name, command, [password_hash, encoded]))
      end

      private def chmod(name : String, path : String, mode : Int32) : Nil
        result = exec(name, ["chmod", mode.to_s(8).rjust(4, '0'), path], timeout: 30.seconds)
        raise Host::Error.new("couldn't chmod #{path} in #{name}: #{result.stderr.strip}") unless result.success?
      end

      private def open_file(name : String, path : String) : Int64
        command = Parsers::QemuAgent.command("guest-file-open") do |json|
          json.field "path", path
          json.field "mode", "w"
        end
        Parsers::QemuAgent.handle(call(name, command))
      end

      private def close_file(name : String, handle : Int64) : Nil
        command = Parsers::QemuAgent.command("guest-file-close") do |json|
          json.field "handle", handle
        end
        call(name, command)
      end

      private def start(name : String, argv : Array(String), encoded_input : String?, redact : Array(String)) : Int64
        command = Parsers::QemuAgent.command("guest-exec") do |json|
          json.field "path", argv.first
          json.field "arg" do
            json.array { argv[1..].each { |argument| json.string(argument) } }
          end
          json.field "capture-output", true
          json.field "input-data", encoded_input if encoded_input
        end
        Parsers::QemuAgent.pid(call(name, command, redact))
      end

      private def await(name : String, pid : Int64, timeout : Time::Span, redact : Array(String), reporter : Jobs::Reporter?) : HostTypes::ExecResult
        started = Time.instant
        interval = poll_interval
        loop do
          reporter.try(&.check_cancelled!)
          raise Host::Error.new("Hot Dish is shutting down") if Runtime.stopping?
          command = Parsers::QemuAgent.command("guest-exec-status") do |json|
            json.field "pid", pid
          end
          status = Parsers::QemuAgent.exec_status(call(name, command, redact))
          if status.exited
            return HostTypes::ExecResult.new(
              status.exit_code,
              scrub(status.stdout, redact),
              scrub(status.stderr, redact)
            )
          end
          return HostTypes::ExecResult.new(-1, "", "", true) if Time.instant - started >= timeout
          sleep interval
          interval = Math.min(interval * 2, max_poll_interval)
        end
      end

      private def scrub(bytes : Bytes, redact : Array(String)) : String
        Shell.redact(String.new(bytes).scrub, redact)
      end

      private def call(name : String, command : String, redact : Array(String) = [] of String) : String
        result = Virsh.agent_command(name, command, COMMAND_WAIT, redact, CALL_TIMEOUT)
        unless result.success?
          error = Virsh.failure(result, redact)
          detail = error.message || ""
          raise Host::AgentUnavailable.new(detail) if agent_unavailable?(detail)
          raise error
        end
        result.stdout
      end

      private def agent_unavailable?(text : String) : Bool
        text.includes?("Guest agent is not responding") || text.includes?("QEMU guest agent is not connected") || text.includes?("domain is not running") || text.includes?("timed out")
      end
    end
  end
end
