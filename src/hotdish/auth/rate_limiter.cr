module Hotdish
  module Auth
    class RateLimiter
      def initialize(@rate_per_second : Float64, @capacity : Float64)
        @tokens = @capacity
        @updated = Time.monotonic
        @mutex = Mutex.new
      end

      def take?(now : Time::Span = Time.monotonic) : Bool
        @mutex.synchronize do
          elapsed = (now - @updated).total_seconds
          @tokens = Math.min(@capacity, @tokens + elapsed * @rate_per_second) if elapsed > 0
          @updated = now
          if @tokens >= 1
            @tokens -= 1
            true
          else
            false
          end
        end
      end

      def reset : Nil
        @mutex.synchronize do
          @tokens = @capacity
          @updated = Time.monotonic
        end
      end
    end

    @@bcrypt_limiter = RateLimiter.new(5.0, 5.0)

    def self.bcrypt_limiter : RateLimiter
      @@bcrypt_limiter
    end
  end
end
