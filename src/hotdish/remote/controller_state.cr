module Hotdish
  module Remote
    class ControllerState
      getter streams = StreamBroker.new
      property registry = SessionRegistry.new
      property liveness = Liveness.new
      property listener : Listener? = nil
      property wired = false
    end
  end
end
