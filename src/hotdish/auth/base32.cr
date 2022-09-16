require "./errors"

module Hotdish
  module Auth
    module Base32
      ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"

      def self.encode(data : Bytes) : String
        buffer = 0
        bits = 0
        String.build do |io|
          data.each do |byte|
            buffer = (buffer << 8) | byte.to_i
            bits += 8
            while bits >= 5
              io << ALPHABET[(buffer >> (bits - 5)) & 31]
              bits -= 5
            end
            buffer &= (1 << bits) - 1
          end
          io << ALPHABET[(buffer << (5 - bits)) & 31] if bits > 0
        end
      end

      def self.decode(text : String) : Bytes
        cleaned = text.upcase.gsub(/[\s=-]/, "")
        raise Error.new("that secret isn't valid base32") if cleaned.empty?
        buffer = 0
        bits = 0
        out = IO::Memory.new
        cleaned.each_char do |char|
          index = ALPHABET.index(char)
          raise Error.new("that secret isn't valid base32") unless index
          buffer = (buffer << 5) | index
          bits += 5
          if bits >= 8
            out.write_byte(((buffer >> (bits - 8)) & 0xff).to_u8)
            bits -= 8
            buffer &= (1 << bits) - 1
          end
        end
        out.to_slice.dup
      end
    end
  end
end
