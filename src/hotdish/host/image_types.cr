require "json"
require "./types"

module Hotdish
  module HostTypes
    record ImageFile,
      file : String,
      size_bytes : Int64,
      modified_at : Int64,
      sha256 : String? = nil,
      sha512 : String? = nil,
      source_url : String? = nil,
      published : String? = nil,
      downloaded_at : Int64? = nil do
      include JSON::Serializable
    end

    record ImageManifest,
      sha256 : String,
      sha512 : String? = nil,
      source_url : String = "",
      published : String? = nil,
      downloaded_at : Int64 = 0_i64 do
      include JSON::Serializable
    end
  end
end
