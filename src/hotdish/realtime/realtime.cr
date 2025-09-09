require "log"

module Hotdish
  module Realtime
    Log = ::Log.for("realtime")

    class Error < Exception
    end

    alias Clock = Proc(Time::Span)

    MONOTONIC_BASE = Time.monotonic

    def self.monotonic : Time::Span
      (Time.monotonic - MONOTONIC_BASE)
    end

    def self.clock : Clock
      -> { Realtime.monotonic }
    end
  end
end
