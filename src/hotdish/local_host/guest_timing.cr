require "../host"

module Hotdish
  class LocalHost < Host
    class GuestTiming
      property poll_interval : Time::Span = 3.seconds
      property progress_interval : Time::Span = 15.seconds
      property cloud_init_timeout : Time::Span = 30.minutes
      property script_timeout : Time::Span = 30.minutes
      property agent_wait_override : Time::Span? = nil
    end
  end
end
