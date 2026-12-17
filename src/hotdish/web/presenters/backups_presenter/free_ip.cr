module Hotdish
  module Web
    module Presenters
      module BackupsPresenter
        record FreeIp, address : String, host_id : Int64, subnet : String, vlan : Int32? = nil do
          def label : String
            vlan.try { |tag| "#{address} (#{subnet}, VLAN #{tag})" } || "#{address} (#{subnet})"
          end
        end
      end
    end
  end
end
