module Hotdish
  module Backups
    module Tools
      class_property zstd : String = "zstd"
      class_property age : String = "age"
      class_property qemu_img : String = "qemu-img"
      class_property poll_interval : Time::Span = 1.second
      class_property ping_interval : Time::Span = 5.seconds
      class_property thaw_retry_delay : Time::Span = 2.seconds
      class_property agent_timeout : Time::Span? = nil
    end
  end
end
