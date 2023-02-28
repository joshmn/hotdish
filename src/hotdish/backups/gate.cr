require "./backups"

module Hotdish
  module Backups
    class Gate
      @@gates = {} of Int64 => Gate
      @@mutex = Mutex.new

      def self.for(host_id : Int64) : Gate
        @@mutex.synchronize { @@gates[host_id] ||= new }
      end

      def self.reset : Nil
        @@mutex.synchronize { @@gates.clear }
      end

      def initialize
        @slot = Channel(Nil).new(1)
        @busy = false
      end

      def busy? : Bool
        @busy
      end

      def acquire(reporter : Jobs::Reporter) : Nil
        announced = false
        loop do
          select
          when @slot.send(nil)
            @busy = true
            return
          when timeout(1.second)
            unless announced
              reporter.log("waiting for another backup or restore on this host to finish")
              announced = true
            end
            reporter.check_cancelled!
          end
        end
      end

      def release : Nil
        @busy = false
        select
        when @slot.receive
        else
        end
      end
    end
  end
end
