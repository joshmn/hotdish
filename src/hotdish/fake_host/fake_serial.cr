require "../host"

module Hotdish
  class FakeHost < Host
    class FakeSerial
      def self.open(host : FakeHost, name : String) : IO
        input_reader, input_writer = IO.pipe
        output_reader, output_writer = IO.pipe
        output_writer.sync = true
        input_writer.sync = true
        spawn { new(host, name, input_reader, output_writer).run }
        IO::Stapled.new(output_reader, input_writer, true)
      end

      def initialize(@host : FakeHost, @name : String, @input : IO, @output : IO)
      end

      def run : Nil
        @output << "Ubuntu 22.04.1 LTS #{@name} ttyS0\r\n\r\n"
        prompt
        line = String::Builder.new
        buffer = Bytes.new(256)
        loop do
          count = @input.read(buffer)
          break if count == 0
          buffer[0, count].each do |byte|
            case byte
            when 13_u8, 10_u8
              @output << "\r\n"
              answer(line.to_s)
              line = String::Builder.new
              prompt
            when 127_u8, 8_u8
              @output << "\b \b" if line.bytesize > 0
              text = line.to_s
              line = String::Builder.new
              line << text.byte_slice(0, text.bytesize - 1) if text.bytesize > 0
            else
              line.write_byte(byte)
              @output.write_byte(byte)
            end
          end
        end
      rescue IO::Error
      ensure
        @output.close rescue nil
        @input.close rescue nil
      end

      private def prompt : Nil
        @output << "root@#{@name}:~# "
      end

      private def answer(command : String) : Nil
        text = command.strip
        return if text.empty?
        if text == "exit" || text == "logout"
          @output << "logout\r\n"
          @output << "Ubuntu 22.04.1 LTS #{@name} ttyS0\r\n\r\n"
          return
        end
        result = @host.canned(@name, text)
        (result.stdout + result.stderr).each_line { |line| @output << line << "\r\n" }
      end
    end
  end
end
