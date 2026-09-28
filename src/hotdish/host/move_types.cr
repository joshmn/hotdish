require "json"
require "./types"

module Hotdish
  module HostTypes
    MOVE_AGENT_VERSION = "0.1.33"

    record MoveInfo, tailscale : String?, addresses : Array(String), disk_free_bytes : Int64 do
      include JSON::Serializable
    end

    record MoveSource,
      xml : String,
      disk_path : String,
      format : String,
      bytes : Int64,
      virtual_bytes : Int64,
      backing_file : String? = nil do
      include JSON::Serializable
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
      expected_bytes : Int64 do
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
      connect_seconds : Int32 = 30 do
      include JSON::Serializable

      def probe? : Bool
        purpose == "probe"
      end
    end

    record MoveTransfer, address : String, bytes : Int64, sha256 : String, seconds : Float64 do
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
      guest_network : String = "netplan" do
      include JSON::Serializable
    end
  end
end
