require "./framework"

module Hotdish
  module Web
    class HeadOutput < IO
      @original : IO
      @bytes_written = 0_i64
      @closed = false

      def initialize(@context : HTTP::Server::Context)
        @original = @context.response.output
      end

      def read(slice : Bytes) : NoReturn
        raise IO::Error.new("response output is write-only")
      end

      def write(slice : Bytes) : Nil
        raise IO::Error.new("response output is closed") if @closed
        @bytes_written += slice.bytesize
      end

      def flush : Nil
      end

      def reset : Nil
        @bytes_written = 0_i64
      end

      def close : Nil
        return if @closed
        response = @context.response
        status = response.status
        unless response.headers.has_key?("Content-Length") || status.not_modified? || status.no_content? || status.informational?
          response.content_length = @bytes_written > 0 ? @bytes_written : @context.content.try(&.bytesize) || 0
        end
        @closed = true
        @original.close
      end

      def closed? : Bool
        @closed
      end
    end
  end
end
