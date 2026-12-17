module Hotdish
  module Web
    module Presenters
      module BackupsPresenter
        record RestoreDay, key : String, label : String, points : Array(RestorePoint)
      end
    end
  end
end
