require "json"

module Hotdish
  module HostTypes
    record ImportDisk,
      target : String,
      source : String,
      block : Bool,
      bytes : Int64,
      serial : String? = nil,
      in_place : Bool = false,
      copy_reason : String? = nil do
      include JSON::Serializable
    end

    record ImportNic, mac : String, bridge : String?, network : String? do
      include JSON::Serializable
    end

    record ImportLook,
      info : DomainInfo,
      disks : Array(ImportDisk),
      nics : Array(ImportNic),
      agent : Bool,
      os_id : String? = nil,
      os_version : String? = nil,
      os_name : String? = nil,
      users : Array(String) = [] of String,
      interfaces : Array(GuestInterface) = [] of GuestInterface,
      gateway : String? = nil,
      snapshots : Array(String) = [] of String,
      notes : Array(String) = [] of String do
      include JSON::Serializable
    end

    record ImportSurvey, looks : Array(ImportLook), notes : Array(String) do
      include JSON::Serializable
    end

    record ImportDiskSpec, target : String, path : String, bytes : Int64, source : String? = nil do
      include JSON::Serializable
    end

    record ImportSpec,
      name : String,
      uuid : String,
      disks : Array(ImportDiskSpec),
      watchdog : Bool,
      return_memory : Bool = true,
      copy_mib : Int32 = 0 do
      include JSON::Serializable
    end
  end
end
