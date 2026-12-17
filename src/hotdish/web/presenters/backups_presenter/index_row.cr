module Hotdish
  module Web
    module Presenters
      module BackupsPresenter
        record IndexRow,
          vm : ::Hotdish::VMs::VM,
          schedule : BK::Schedule,
          last : BK::Backup?,
          next_at : Int64?,
          drill : BK::Drill?,
          job : ::Hotdish::Jobs::Job?,
          ready : Bool
      end
    end
  end
end
