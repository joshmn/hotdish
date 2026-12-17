module Hotdish
  module Remote
    module Agent
      class RuntimeState
        property client : Client?
        property configs : ConfigStore?
        property connector : TLSConnector?
        property configured_url : String?
        getter upgrading = Atomic(Bool).new(false)
      end
    end
  end
end
