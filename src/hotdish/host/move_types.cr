require "json"
require "./types"

module Hotdish
  module HostTypes
    MOVE_AGENT_VERSION = "0.1.33"
    MOVE_DISKS_FEATURE = "move_disks"

    record MoveFile,
      name : String,
      path : String,
      bytes : Int64,
      virtual_bytes : Int64,
      format : String,
      drive : String,
      backing : String? = nil,
      top : Bool = true do
      include JSON::Serializable
    end

    record MoveSnapshot, name : String, xml : String do
      include JSON::Serializable
    end

    record MoveFileTransfer, name : String, bytes : Int64, sha256 : String do
      include JSON::Serializable
    end

    record MoveInfo, tailscale : String?, addresses : Array(String), disk_free_bytes : Int64 do
      include JSON::Serializable
    end

    record MoveSource,
      xml : String,
      disk_path : String,
      format : String,
      bytes : Int64,
      virtual_bytes : Int64,
      backing_file : String? = nil,
      files : Array(MoveFile) = [] of MoveFile,
      snapshots : Array(MoveSnapshot) = [] of MoveSnapshot do
      include JSON::Serializable

      def all_files : Array(MoveFile)
        return files unless files.empty?
        [MoveFile.new(File.basename(disk_path), disk_path, bytes, virtual_bytes, format, "vda", backing_file, true)]
      end

      def total_bytes : Int64
        all_files.sum(0_i64, &.bytes)
      end

      def layered? : Bool
        all_files.size > 1 || !snapshots.empty?
      end
    end

    record MoveKeys, ca : String, cert : String, key : String, peer : String do
      include JSON::Serializable

      def to_s(io : IO) : Nil
        io << "MoveKeys(peer: " << peer[0, 12] << ")"
      end

      def inspect(io : IO) : Nil
        to_s(io)
      end
    end

    record MoveReceive,
      vm_name : String,
      purpose : String,
      token : String,
      keys : MoveKeys,
      port : Int32,
      wait_seconds : Int32,
      expected_bytes : Int64,
      files : Array(MoveFile) = [] of MoveFile do
      include JSON::Serializable

      def probe? : Bool
        purpose == "probe"
      end
    end

    record MoveSend,
      vm_name : String,
      purpose : String,
      token : String,
      keys : MoveKeys,
      addresses : Array(String),
      port : Int32,
      disk_path : String? = nil,
      probe_seconds : Int32 = 3,
      connect_seconds : Int32 = 30,
      files : Array(MoveFile) = [] of MoveFile do
      include JSON::Serializable

      def probe? : Bool
        purpose == "probe"
      end
    end

    record MoveTransfer, address : String, bytes : Int64, sha256 : String, seconds : Float64, files : Array(MoveFileTransfer) = [] of MoveFileTransfer do
      include JSON::Serializable

      def rate : Int64
        seconds > 0 ? (bytes / seconds).to_i64 : 0_i64
      end
    end

    record MovePlace,
      vm_name : String,
      xml : String,
      network : NetworkSpec,
      netplan : String,
      vcpus : Int32,
      ram_mb : Int64,
      uuid : String?,
      bytes : Int64,
      virtual_bytes : Int64,
      guest_network : String = "netplan",
      files : Array(MoveFile) = [] of MoveFile,
      snapshots : Array(MoveSnapshot) = [] of MoveSnapshot do
      include JSON::Serializable
    end
  end
end
