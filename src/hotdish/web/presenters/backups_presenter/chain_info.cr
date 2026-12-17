module Hotdish
  module Web
    module Presenters
      module BackupsPresenter
        record ChainInfo, full : Bool, earlier : Int32, restore_bytes : Int64, dependents : Int32, broken : Bool, base_at : Int64? do
          def needs_others? : Bool
            !full && earlier > 0
          end

          def base_date : String
            base_at.try { |stamp| Time.unix(stamp).to_local.to_s("%b %-d") } || "earlier"
          end
        end
      end
    end
  end
end
