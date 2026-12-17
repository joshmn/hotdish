module Hotdish
  module Web
    module Presenters
      module BackupsPresenter
        record Readiness, s3 : Bool, s3_unreadable : Bool, key : Bool, host_id : Int64? = nil do
          def ready? : Bool
            s3 && key
          end
        end
      end
    end
  end
end
