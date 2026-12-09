require "../host"
require "socket"
require "./helper_command"
require "./serial_session"
require "./virsh"
require "./parsers"
require "./cloud_init"

module Hotdish
  class LocalHost < Host
    class Console
      CONSOLE_READ_LIMIT = 256 * 1024

      def initialize(@helper : HelperCommand)
      end

      def console_log(name : String, bytes : Int32 = 65536) : String
        count = bytes.clamp(1, 4 * 1024 * 1024)
        data, _ = console_chunk(name, -count.to_i64, count) || return ""
        String.new(data).scrub
      end

      def console_read(name : String, offset : Int64) : {String, Int64}
        if offset < 0
          count = Math.min(-offset, CONSOLE_READ_LIMIT.to_i64)
          data, size = console_chunk(name, -count, CONSOLE_READ_LIMIT) || return {"", 0_i64}
          complete = complete_utf8_length(data)
          return {String.new(data[0, complete]).scrub, size - (data.size - complete)}
        end
        data, size = console_chunk(name, offset, CONSOLE_READ_LIMIT) || return {"", 0_i64}
        if offset > size
          offset = 0_i64
          data, _size = console_chunk(name, 0_i64, CONSOLE_READ_LIMIT) || return {"", 0_i64}
        end
        complete = complete_utf8_length(data)
        {String.new(data[0, complete]).scrub, offset + complete}
      end

      def open_serial(name : String) : IO
        SerialSession.open("setsid", ["--ctty", "--wait", "virsh", "-c", Virsh::CONNECT_URI, "console", "--force", name])
      end

      def open_vnc(name : String) : IO
        result = Virsh.run(["vncdisplay", name], timeout: Virsh::QUICK)
        raise Error.new("#{name} has no VNC display: #{result.stderr.strip}") unless result.success?
        port = Parsers::Vncdisplay.parse(result.stdout) || raise Error.new("#{name} has no VNC display")
        TCPSocket.new("127.0.0.1", port, connect_timeout: 5.seconds)
      rescue error : Socket::Error | IO::Error
        raise Error.new("couldn't reach the VNC console for #{name}: #{error.message}")
      end

      private def console_chunk(name : String, offset : Int64, max : Int32) : {Bytes, Int64}?
        raise Error.new("#{name} isn't a valid VM name") unless CloudInit::NAME_PATTERN.matches?(name)
        command, args = @helper.command(["console-read", name, offset.to_s, max.to_s])
        result = Shell.run(command, args, timeout: Virsh::QUICK)
        unless result.success?
          detail = result.stderr.strip
          return if detail.downcase.includes?("no such file") || detail.downcase.includes?("not found")
          raise Error.new("reading the console of #{name} failed: #{detail.presence || "exit #{result.exit_code}"}")
        end
        size = result.stderr.strip.lines.last?.try(&.strip.to_i64?) || raise Error.new("reading the console of #{name} didn't report a size")
        {result.stdout.to_slice.dup, size}
      end

      private def complete_utf8_length(bytes : Bytes) : Int32
        size = bytes.size
        return size if size == 0 || bytes[size - 1] < 0x80
        index = size - 1
        back = 0
        while index >= 0 && back < 3 && (bytes[index] & 0xC0) == 0x80
          index -= 1
          back += 1
        end
        return size if index < 0
        lead = bytes[index]
        needed = if lead >= 0xF0
                   4
                 elsif lead >= 0xE0
                   3
                 elsif lead >= 0xC0
                   2
                 else
                   1
                 end
        size - index >= needed ? size : index
      end
    end
  end
end
