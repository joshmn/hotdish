require "digest/sha256"
require "./backups"

module Hotdish
  module Backups
    class HashingWriter < IO
      getter bytes : Int64 = 0_i64
      @digest : ::Digest::SHA256

      def initialize(@io : IO)
        @digest = ::Digest::SHA256.new
      end

      def write(slice : Bytes) : Nil
        @io.write(slice)
        @digest.update(slice)
        @bytes += slice.size
      end

      def read(slice : Bytes) : Int32
        raise IO::Error.new("this stream is write only")
      end

      def hexdigest : String
        @digest.final.hexstring
      end
    end
  end
end
