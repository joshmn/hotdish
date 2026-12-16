require "../host"

module Hotdish
  module VMs
    class ShutdownWait
      def initialize(@host : Host, @name : String, @timeout : Time::Span, @allow_crashed : Bool = false)
      end

      def call(& : ->) : Bool
        deadline = Time.instant + @timeout
        loop do
          info = @host.domain(@name)
          return true if info.nil? || info.state.shut_off? || (@allow_crashed && info.state.crashed?)
          return false if Time.instant >= deadline
          yield
        end
      end
    end
  end
end
