require "json"
require "./types"

module Hotdish
  module HostTypes
    record IsoFile, name : String, size_bytes : Int64, modified_at : Int64 do
      include JSON::Serializable
    end

    record IsoFolder, folder : String, files : Array(IsoFile), free_bytes : Int64, total_bytes : Int64 do
      include JSON::Serializable
    end

    record IsoDownload, folder : String, name : String, url : String, sha256 : String? = nil, sha512 : String? = nil do
      include JSON::Serializable
    end

    record IsoAdded, name : String, size_bytes : Int64, sha256 : String do
      include JSON::Serializable
    end

    record IsoUpload, folder : String, upload_id : String, name : String, size_bytes : Int64 do
      include JSON::Serializable
    end

    record IsoInstallSpec,
      name : String,
      vcpus : Int32,
      ram_mb : Int64,
      disk_gb : Int64,
      folder : String,
      iso : String,
      drivers_iso : String?,
      network : NetworkSpec,
      firmware : String,
      osinfo : String,
      windows : Bool,
      tpm : Bool,
      virt_type : String,
      firewall_rules : Array(FirewallRule)? = nil,
      cpu_mode : String = "host-model",
      return_memory : Bool = true do
      include JSON::Serializable
    end
  end
end
