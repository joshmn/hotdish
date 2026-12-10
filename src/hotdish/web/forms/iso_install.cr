module Hotdish
  module Web
    module Forms
      record IsoInstall,
        name : String = "",
        iso_id : Int64? = nil,
        drivers_iso_id : Int64? = nil,
        system : String = "linux",
        firmware : String = "",
        tpm : String = "",
        vcpus : String = "",
        ram : String = "",
        disk : String = "",
        address : String? = nil,
        protected : Bool = true,
        firewall_ids : Array(Int64) = [] of Int64
    end
  end
end
