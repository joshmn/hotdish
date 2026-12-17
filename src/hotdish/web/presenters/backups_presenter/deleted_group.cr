module Hotdish
  module Web
    module Presenters
      module BackupsPresenter
        record DeletedGroup, vm_name : String, items : Array(Item), bytes : Int64, newest_at : Int64, restore_id : Int64? do
          def count : Int32
            items.size
          end
        end
      end
    end
  end
end
