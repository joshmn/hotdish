module Hotdish
  module S3
    class RateLimit
      @lock = Mutex.new
      @next = Time.instant
      property cancel : Proc(Nil)?

      def initialize(@kib : Int32, @cancel : Proc(Nil)? = nil)
      end

      def enabled? : Bool
        @kib > 0
      end

      def chunk_size : Int32
        enabled? ? (@kib.to_i64 * 1024 // 10).clamp(1, 1024 * 1024).to_i32 : 1024 * 1024
      end

      def consume(bytes : Int32) : Nil
        return unless enabled? && bytes > 0
        deadline = @lock.synchronize do
          @next = {@next, Time.instant}.max + (bytes / (@kib * 1024_i64)).seconds
        end
        while (delay = deadline - Time.instant) >= 5.milliseconds
          @cancel.try(&.call)
          sleep({delay, 100.milliseconds}.min)
        end
      end

      class Reader < IO
        def initialize(@source : IO, @limit : RateLimit)
        end

        def read(slice : Bytes) : Int32
          bytes = @source.read(slice[0, {slice.size, @limit.chunk_size}.min])
          @limit.consume(bytes)
          bytes
        end

        def write(slice : Bytes) : Nil
          raise IO::Error.new("read-only upload stream")
        end
      end
    end
  end
end
