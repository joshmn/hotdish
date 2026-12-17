module Hotdish
  module Web
    module Presenters
      module BackupsPresenter
        record Estimate, low : Int64, high : Int64, samples : Int32 do
          def measured? : Bool
            samples > 0
          end

          def text : String
            return "about 1 min" if high <= 60
            low_min = {low // 60, 1_i64}.max
            high_min = (high + 59) // 60
            if high_min >= 120
              low_h = {(low / 3600.0).round.to_i, 1}.max
              high_h = {(high / 3600.0).round.to_i, low_h}.max
              return low_h == high_h ? "about #{low_h} h" : "about #{low_h} to #{high_h} h"
            end
            low_min >= high_min ? "about #{high_min} min" : "about #{low_min} to #{high_min} min"
          end
        end
      end
    end
  end
end
