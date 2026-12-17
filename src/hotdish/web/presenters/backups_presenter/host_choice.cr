module Hotdish
  module Web
    module Presenters
      module BackupsPresenter
        record HostChoice, id : Int64, name : String, reason : String? = nil do
          def available? : Bool
            reason.nil?
          end
        end
      end
    end
  end
end
