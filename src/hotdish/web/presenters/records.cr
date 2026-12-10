require "./params"
require "../../host/types"
require "../../jobs/runner"
require "../../vms/vm"
require "../../vms/ip_pool"
require "../../vms/drift"

module Hotdish
  module Web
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

    record SubnetForm, host_id : Int64?, cidr : String, gateway : String, dns : String, excluded : String, vlan : String = "" do
      def self.defaults : SubnetForm
        new(nil, "", "", Hotdish::Settings.get("vm.dns", "").split(',').map(&.strip).reject(&.empty?).join(", "), "")
      end

      def self.from_fields(fields : Params::Fields) : SubnetForm
        new(
          Params.text(fields, "host_id").try(&.to_i64?),
          Params.text(fields, "cidr") || "",
          Params.text(fields, "gateway") || "",
          Params.words(fields, "dns").join(", "),
          Params.words(fields, "excluded").join("\n"),
          Params.text(fields, "vlan") || ""
        )
      end
    end

    record Ipv6Form, host_id : Int64?, cidr : String, mode : String, gateway : String, dns : String, excluded : String, vlan : String = "" do
      def self.defaults : Ipv6Form
        new(nil, "", "routed", "", Hotdish::Settings.get("vm.dns6", "").split(',').map(&.strip).reject(&.empty?).join(", "), "")
      end

      def self.from_fields(fields : Params::Fields) : Ipv6Form
        new(
          Params.text(fields, "host_id").try(&.to_i64?),
          Params.text(fields, "cidr") || "",
          Params.text(fields, "mode") == "on_link" ? "on_link" : "routed",
          Params.text(fields, "gateway") || "",
          Params.words(fields, "dns").join(", "),
          Params.words(fields, "excluded").join(", "),
          Params.text(fields, "vlan") || ""
        )
      end
    end

    record HostDrift, host : HostRow, report : Hotdish::VMs::Drift::Report?, checked_at : Int64?, problem : String?

    record CreateForm,
      name : String,
      host_id : Int64?,
      image_id : Int64?,
      vcpus : String,
      ram : String,
      disk : String,
      address : String?,
      ssh_key_ids : Array(Int64)?,
      script_ids : Array(Int64),
      baseline : Bool,
      protected : Bool,
      private_network_ids : Array(Int64) = [] of Int64,
      firewall_ids : Array(Int64) = [] of Int64,
      password_mode : String = "none",
      ssh_password : Bool = false,
      ip_version : String = "both",
      address6 : String? = nil,
      os : String = Hotdish::OsProfiles::DEFAULT_ID,
      extra_ipv4 : String = "",
      extra_ipv6 : String = "" do
      PASSWORD_MODES = {"none", "set", "generate"}

      def self.defaults : CreateForm
        image = Hotdish::VMs::Images.find_by_name?(Hotdish::Settings.string("vm.image")) || Hotdish::VMs::Images.enabled.first?
        os = Hotdish::VMs::Systems.default_id
        os = Hotdish::OsProfiles::DEFAULT_ID unless Hotdish::VMs::Systems.find?(os)
        new("", nil, image.try(&.id), Hotdish::Settings.int("vm.vcpus").to_s,
          Params.mb_label(Hotdish::Settings.int("vm.ram_mb").to_i64), Params.gb_label(Hotdish::Settings.int("vm.disk_gb").to_i64),
          nil, nil, [] of Int64, Hotdish::Settings.bool("vm.baseline_default"), true, os: os)
      end

      def self.from_fields(fields : Params::Fields) : CreateForm
        base = defaults
        ids = Params.list(fields, "ssh_key_ids").try(&.compact_map(&.to_i64?))
        ids = [] of Int64 if ids.nil? && Params.text(fields, "ssh_keys_sent")
        address = Params.text(fields, "address_mode") == "auto" ? nil : Params.text(fields, "address")
        new(
          Params.text(fields, "name") || "",
          Params.text(fields, "host_id").try(&.to_i64?),
          Params.text(fields, "image_id").try(&.to_i64?) || base.image_id,
          Params.text(fields, "vcpus") || base.vcpus,
          Params.text(fields, "ram") || base.ram,
          Params.text(fields, "disk") || base.disk,
          address,
          ids,
          (Params.list(fields, "script_ids") || [Params.text(fields, "script_id")].compact).compact_map(&.to_i64?),
          Params.bool_or(Params.text(fields, "baseline"), base.baseline),
          Params.bool_or(Params.text(fields, "protected"), true),
          (Params.list(fields, "private_network_ids") || [] of String).compact_map(&.to_i64?),
          (Params.list(fields, "firewall_ids") || [] of String).compact_map(&.to_i64?),
          Params.text(fields, "password_mode").try { |mode| mode if PASSWORD_MODES.includes?(mode) } || "none",
          Params.bool_or(Params.text(fields, "ssh_password"), false),
          {"both", "ipv4", "ipv6"}.includes?(Params.text(fields, "ip_version")) ? Params.text(fields, "ip_version").not_nil! : "both",
          Params.text(fields, "address6"),
          Params.text(fields, "os") || base.os,
          Params.text(fields, "extra_ipv4") || "",
          Params.text(fields, "extra_ipv6") || ""
        )
      end
    end
  end
end
