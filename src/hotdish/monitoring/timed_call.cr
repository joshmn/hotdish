module Hotdish
  module Monitoring
    class TimedCall
      @in_flight = Set(String).new

      def in_flight?(key : String) : Bool
        @in_flight.includes?(key)
      end

      def clear : Nil
        @in_flight.clear
      end

      def call(span : Time::Span, key : String? = nil, &block : -> T) : T? forall T
        if key
          return nil if @in_flight.includes?(key)
          @in_flight << key
        end
        channel = Channel(T?).new(1)
        spawn(name: "monitoring-timeout") do
          begin
            channel.send(block.call)
          rescue error
            Log.warn(exception: error) { "a background call failed" }
            channel.send(nil)
          ensure
            @in_flight.delete(key) if key
          end
        end
        select
        when result = channel.receive
          result
        when timeout(span)
          Log.warn { "a background call gave up after #{span.total_seconds.to_i}s" }
          nil
        end
      end
    end
  end
end
