module Hotdish
  module Isos
    record Listing, isos : Array(Iso), folder : String, free_bytes : Int64?, total_bytes : Int64?, error : String?
  end
end
