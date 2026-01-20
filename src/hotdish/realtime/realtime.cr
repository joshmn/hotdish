require "log"

module Hotdish
  module Realtime
    Log = ::Log.for("realtime")

    class Error < Exception
    end

    alias Clock = Proc(Time::Span)

    MONOTONIC_BASE = Time.instant

    def self.monotonic : Time::Span
      MONOTONIC_BASE.elapsed
    end

    def self.clock : Clock
      -> { Realtime.monotonic }
    end
  end
end
