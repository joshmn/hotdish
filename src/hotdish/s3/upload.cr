module Hotdish
  module S3
    record Upload, bytes : Int64, sha256 : String, parts : Int32
  end
end
