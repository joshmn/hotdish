require "../remote"
require "../../realtime/root_shell"
require "./connector"

module Hotdish
  module Remote
    module Agent
      class StreamPump
        property root_shell : Proc(Int32, Int32, Realtime::Pty) = ->(cols : Int32, rows : Int32) { Realtime::RootShell.spawn(cols, rows) }

        def initialize(@host : Host, @connector : Connector)
        end

        def open(kind : String, vm : String, token : String, cols : Int32? = nil, rows : Int32? = nil) : Nil
          if kind == Realtime::RootShell::KIND
            pty = @root_shell.call((cols || 80).clamp(1, 1000), (rows || 24).clamp(1, 1000))
            Log.info { "opened a root shell for the panel" }
            spawn(name: "remote-root-shell") { bridge_shell(pty, token) }
            return
          end
          io = case kind
               when "vnc"    then @host.open_vnc(vm)
               when "serial" then @host.open_serial(vm)
               else               raise Host::Error.new("unknown stream kind #{kind}")
               end
          spawn(name: "remote-stream-#{vm}") { bridge(io, token) }
        end

        def bridge_shell(pty : Realtime::Pty, token : String) : Nil
          socket = @connector.stream(token)
          socket.on_binary do |bytes|
            pty.io.write(bytes)
          rescue IO::Error
            socket.close rescue nil
          end
          socket.on_message do |text|
            size = Realtime::RootShell.parse_resize(text)
            pty.resize(size[0], size[1]) if size
          end
          socket.on_close { |_code, _reason| pty.io.close rescue nil }
          spawn(name: "remote-root-shell-reader") do
            buffer = Bytes.new(16384)
            begin
              while (count = pty.io.read(buffer)) > 0
                socket.send(buffer[0, count])
              end
            rescue IO::Error | OpenSSL::SSL::Error
            ensure
              socket.close rescue nil
            end
          end
          socket.run
        rescue error
          Log.warn { "root shell stream #{token[0, 6]} ended with an error: #{error.message}" }
        ensure
          code = pty.terminate
          Log.info { "root shell for the panel closed#{code ? " with code #{code}" : ""}" }
        end

        def bridge(io : IO, token : String) : Nil
          socket = @connector.stream(token)
          socket.on_binary do |bytes|
            io.write(bytes)
            io.flush
          rescue IO::Error
            socket.close rescue nil
          end
          socket.on_message do |text|
            io.write(text.to_slice)
            io.flush
          rescue IO::Error
            socket.close rescue nil
          end
          socket.on_close { |_code, _reason| io.close rescue nil }
          spawn(name: "remote-stream-reader") do
            buffer = Bytes.new(16384)
            begin
              while (count = io.read(buffer)) > 0
                socket.send(buffer[0, count])
              end
            rescue IO::Error | OpenSSL::SSL::Error
            ensure
              socket.close rescue nil
            end
          end
          socket.run
        rescue error
          Log.warn { "stream #{token[0, 6]} ended with an error: #{error.message}" }
        ensure
          io.close rescue nil
        end
      end
    end
  end
end
