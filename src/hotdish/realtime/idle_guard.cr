require "./realtime"

module Hotdish
  module Realtime
    class IdleGuard
      getter limit : Time::Span

      def initialize(@limit : Time::Span, @clock : Clock = Realtime.clock)
        @last = @clock.call
      end

      def touch : Nil
        @last = @clock.call
      end

      def idle_for : Time::Span
        @clock.call - @last
      end

      def expired? : Bool
        @limit > Time::Span.zero && idle_for >= @limit
      end

      def remaining : Time::Span
        left = @limit - idle_for
        left < Time::Span.zero ? Time::Span.zero : left
      end
    end
  end
end
