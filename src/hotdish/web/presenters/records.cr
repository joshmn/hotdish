require "../params"
require "../../host/types"
require "../../jobs/runner"
require "../../vms/vm"
require "../../vms/ip_pool"
require "../../vms/drift"
require "../../vms/pending"

module Hotdish
  module Web
    module Presenters
      record HostRow,
        id : Int64,
        name : String,
        kind : String,
        status : String,
        last_seen_at : Int64?,
        stats : HostTypes::HostStats? = nil,
        accepts_new_vms : Bool = true do
        def online? : Bool
          status == "online"
        end

        def open? : Bool
          online? && accepts_new_vms
        end
      end

      record VmRow,
        vm : Hotdish::VMs::VM,
        host_name : String,
        image_name : String,
        state : String,
        stats : HostTypes::DomainStats?,
        last_backup : Int64?,
        next_backup : Int64?,
        backup_failed : Bool = false,
        restart_pending : Bool = false,
        restart_at : Int64? = nil do
        def needs_attention? : Bool
          backup_failed || state.in?("failed", "crashed", "host_offline")
        end
      end

      record PrivatePeer, name : String, address : String
      record PrivateMembership, network_id : Int64, name : String, address : String, interface : String = "", peers : Array(PrivatePeer) = [] of PrivatePeer
      record PrivateChoice, id : Int64, name : String, host_id : Int64, cidr : String
      record FreeAddress, address : String, host_id : Int64, subnet : String, vlan : Int32? = nil do
        def label : String
          vlan.try { |tag| "#{address} (#{subnet}, VLAN #{tag})" } || "#{address} (#{subnet})"
        end
      end
      record Spark, key : String, label : String, unit : String, points : Array(Float64)
      record ChartSpec, title : String, unit : String, series_json : String, detail : Bool = false, capacity : Float64? = nil, capacity_unit : String = ""
      record HistoryRow, ts : Int64, actor : String, action : String, summary : String, result : String, source_ip : String? = nil
      record AlertRow, id : Int64, rule_key : String, subject : String, message : String, started_at : Int64, acknowledged : Bool

      record SubnetBlock,
        subnet : Hotdish::VMs::IpPool::Subnet,
        addresses : Array(Hotdish::VMs::IpPool::Address) do
        def count(state : String) : Int32
          addresses.count { |address| address.state == state }
        end

        def in_use : Int32
          addresses.count { |address| address.state.in?("used", "reserved") }
        end
      end

      record HostNetwork, host : HostRow, blocks : Array(SubnetBlock), free_count : Int32

      record HostDrift, host : HostRow, report : Hotdish::VMs::Drift::Report?, checked_at : Int64?, problem : String?, waiting : Array({String, Array(Hotdish::VMs::Pending::Change)}) = [] of {String, Array(Hotdish::VMs::Pending::Change)}
    end
  end
end
