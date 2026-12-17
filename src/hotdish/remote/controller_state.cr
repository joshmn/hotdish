module Hotdish
  module Remote
    class ControllerState
      property registry = SessionRegistry.new
      property liveness = Liveness.new
      property listener : Listener? = nil
      property wired = false
    end
  end
end
