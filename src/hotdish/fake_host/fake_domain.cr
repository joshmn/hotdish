require "uuid"
require "../host"

module Hotdish
  class FakeHost < Host
    class FakeDomain
      property name : String
      property uuid : String
      property state : HostTypes::DomainState
      property vcpus : Int32
      property ram_mb : Int64
      property disk_gb : Int64
      property mac : String
      property address : String
      property tailscale_ip : String?
      property autostart : Bool = true
      getter private_nics = {} of String => String
      getter snapshots = [] of HostTypes::SnapshotInfo
      property filter_addresses : Array(String) = [] of String
      property firewall_rules : Array(HostTypes::FirewallRule)? = nil
      property older_setup : Bool = false
      property setup_pending : Bool = false
      property limits : HostTypes::VmLimits = HostTypes::VmLimits.new
      property crash : {Int64, String}? = nil
      property cpu_mode : String = "host-model"
      property watchdog : Bool = false
      property return_memory : Bool = false
      property numa : HostTypes::NumaPin? = nil
      property running_setup : HostTypes::VmSetup? = nil
      property disk_fill : Float64? = nil

      def fill : Float64
        disk_fill || (20 + name.each_char.sum(&.ord) % 55).to_f / 100
      end

      def saved_setup(disks : Array(String), nodes : Array(HostTypes::NumaNode) = [] of HostTypes::NumaNode) : HostTypes::VmSetup
        on = !older_setup
        HostTypes::VmSetup.new(vcpus: vcpus, ram_mb: ram_mb, cpu_mode: cpu_mode, watchdog: watchdog, rng: on, discard: on, crash_recovery: on, return_memory: return_memory, disks: (["vda"] + disks).sort, placement: placement(nodes))
      end

      def placement(nodes : Array(HostTypes::NumaNode)) : HostTypes::CpuPlacement
        pin = numa || return HostTypes::CpuPlacement.new
        node = nodes.find(&.id.==(pin.node)) || return HostTypes::CpuPlacement.new
        HostTypes::CpuPlacement.new(cpuset: node.cpus, emulator_pin: node.cpus, memory_mode: pin.strict ? "strict" : "preferred", memory_nodes: node.id.to_s)
      end

      def filter_address : String?
        filter_addresses.first?
      end

      def filter_address=(address : String) : String
        @filter_addresses = [address]
        address
      end

      property base_load : Float64
      getter console : IO::Memory = IO::Memory.new
      getter files = {} of String => {String, Int32}
      getter passwords = {} of String => String
      property ssh_password : Bool = false

      def initialize(@name : String, @uuid : String, @state : HostTypes::DomainState, @vcpus : Int32, @ram_mb : Int64, @disk_gb : Int64, @mac : String, @address : String, @base_load : Float64 = 12.0)
      end

      def up? : Bool
        state.up?
      end

      def to_info : HostTypes::DomainInfo
        HostTypes::DomainInfo.new(
          name: name,
          uuid: uuid,
          state: state,
          vcpus: vcpus,
          max_memory_kb: ram_mb * 1024,
          memory_kb: ram_mb * 1024,
          autostart: autostart,
          persistent: true,
          macs: [mac]
        )
      end
    end
  end
end
