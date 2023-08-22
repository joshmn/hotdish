require "../descriptors"
require "json"
require "./client"

lib LibTTY
  fun ioctl(fd : Int32, request : UInt64, ...) : Int32
end

module Hotdish
  module CLI
    module TerminalSession
      TIOCGWINSZ = {% if flag?(:linux) %}0x5413_u64{% else %}0x40087468_u64{% end %}

      def self.window_size : {Int32, Int32}
        size = uninitialized UInt16[4]
        if LibTTY.ioctl(STDOUT.fd, TIOCGWINSZ, size.to_unsafe) == 0 && size[0] > 0 && size[1] > 0
          {size[1].to_i32, size[0].to_i32}
        else
          {ENV["COLUMNS"]?.try(&.to_i?) || 80, ENV["LINES"]?.try(&.to_i?) || 24}
        end
      end

      def self.run(client : Client, name : String, mode : String) : Int32
        raise Failure.new("ssh and console need a real terminal on stdin and stdout") unless STDIN.tty? && STDOUT.tty?
        cols, rows = window_size
        uri = client.websocket_uri("/ws/terminal/#{URI.encode_path_segment(name)}", {"mode" => mode, "cols" => cols.to_s, "rows" => rows.to_s})
        socket = begin
          HTTP::WebSocket.new(uri, client.auth_headers)
        rescue error : IO::Error | Socket::Error
          raise Failure.new("couldn't open the terminal session: #{error.message}")
        end
        done = Channel(Nil).new(1)
        problem = nil.as(String?)
        socket.on_binary do |bytes|
          STDOUT.write(bytes)
          STDOUT.flush
        end
        socket.on_message do |text|
          begin
            parsed = JSON.parse(text)
            problem = parsed["message"]?.try(&.as_s?) if parsed["type"]?.try(&.as_s?) == "error"
          rescue JSON::ParseException
            nil
          end
        end
        socket.on_close { |_code, _reason| done.send(nil) rescue nil }
        spawn(name: "cli-terminal-socket") do
          socket.run
        rescue IO::Error
          nil
        ensure
          done.send(nil) rescue nil
        end
        Signal::WINCH.trap do
          next if socket.closed?
          width, height = window_size
          socket.send({type: "resize", cols: width, rows: height}.to_json) rescue nil
        end
        Hotdish.set_blocking(STDIN.fd, false)
        begin
          STDIN.raw do
            spawn(name: "cli-terminal-stdin") { pump_stdin(socket) }
            done.receive
          end
        ensure
          Hotdish.set_blocking(STDIN.fd, true)
          Signal::WINCH.reset
          socket.close rescue nil
        end
        STDOUT.puts
        if message = problem
          STDERR.puts message
          return 1
        end
        0
      end

      private def self.pump_stdin(socket : HTTP::WebSocket) : Nil
        buffer = Bytes.new(4096)
        until socket.closed?
          count = STDIN.read(buffer)
          break if count == 0
          socket.send(buffer[0, count])
        end
      rescue IO::Error
        nil
      end
    end
  end
end
