require "../remote"
require "./connector"

module Hotdish
  module Remote
    module Agent
      class StreamPump
        def initialize(@host : Host, @connector : Connector)
        end

        def open(kind : String, vm : String, token : String) : Nil
          io = case kind
               when "vnc"    then @host.open_vnc(vm)
               when "serial" then @host.open_serial(vm)
               else               raise Host::Error.new("unknown stream kind #{kind}")
               end
          spawn(name: "remote-stream-#{vm}") { bridge(io, token) }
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
