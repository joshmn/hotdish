module Hotdish
  module Web
    module Presenters
      module BackupsPresenter
        record HostRate, per_second : Float64?, samples : Int32 do
          def measured? : Bool
            !per_second.nil?
          end
        end
      end
    end
  end
end
