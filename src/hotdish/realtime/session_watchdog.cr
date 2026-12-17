module Hotdish
  module Realtime
    module SessionWatchdog
      def check_idle : Bool
        return false unless @guard.expired?
        close("idle too long")
        true
      end

      def tick : Nil
        return if closed?
        return shutdown("signed out") unless @alive.call
        check_idle
      end

      def shutdown(reason : String) : Nil
        close(reason, CloseCode::GOING_AWAY)
      end

      private def watch : Nil
        loop do
          select
          when @done.receive?
            break
          when timeout(@check_interval)
            break if Runtime.stopping?
            tick
          end
        end
      end
    end
  end
end
