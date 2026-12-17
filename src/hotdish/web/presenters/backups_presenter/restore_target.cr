module Hotdish
  module Web
    module Presenters
      module BackupsPresenter
        record RestoreTarget, backup : BK::Backup, chain : ChainInfo?, when_label : String, age : String, bytes : Int64, host_id : Int64, estimates : Hash(Int64, String)
      end
    end
  end
end
