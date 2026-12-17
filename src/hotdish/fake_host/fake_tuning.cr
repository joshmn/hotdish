require "../host"
require "./fake_domain"

module Hotdish
  class FakeHost < Host
    def vm_features(name : String) : HostTypes::VmFeatures
      domain = fetch(name)
      on = !domain.older_setup
      HostTypes::VmFeatures.new(discard: on, rng: on, cpu_weight: on, crash_recovery: on, running: domain.up?, pending_restart: domain.up? && domain.setup_pending)
    end

    def enable_vm_features(name : String) : HostTypes::VmFeatures
      domain = fetch(name)
      if domain.older_setup
        domain.older_setup = false
        domain.setup_pending = domain.up?
      end
      vm_features(name)
    end

    def sets_vm_limits? : Bool
      true
    end

    property shaping : HostTypes::Shaping = HostTypes::Shaping.new

    def set_vm_limits(name : String, mac : String, limits : HostTypes::VmLimits) : Nil
      domain = fetch(name)
      raise Error.new("#{name} has no network interface with MAC #{mac}") unless domain.mac == mac.downcase
      domain.limits = limits
    end

    def vm_limits(name : String) : HostTypes::VmLimits
      fetch(name).limits
    end

    def crash(name : String, kind : String = "panic") : Nil
      domain = fetch(name)
      domain.crash = {Time.utc.to_unix, kind}
      domain.console << (kind == "watchdog" ? "[  412.000000] i6300esb: watchdog expired, resetting\r\n" : "[  412.000000] Kernel panic - not syncing: sysrq triggered crash\r\n")
      domain.console << boot_banner(name)
    end

    def with_crashes(stats : Array(HostTypes::DomainStats)) : Array(HostTypes::DomainStats)
      crashes = @fake.mutex.synchronize { @fake.domains.transform_values(&.crash) }
      stats.map do |entry|
        found = crashes[entry.name]?
        found ? entry.copy_with(crash_at: found[0], crash_kind: found[1]) : entry
      end
    end

    property numa_nodes : Array(HostTypes::NumaNode) = [
      HostTypes::NumaNode.new(0, "0-15,32-47", 128_000_i64),
      HostTypes::NumaNode.new(1, "16-31,48-63", 128_000_i64),
    ]

    def vm_config(name : String) : HostTypes::VmConfig
      domain = fetch(name)
      saved = fake_saved_setup(name, domain)
      HostTypes::VmConfig.new(saved: saved, running: domain.up? ? (domain.running_setup || saved) : nil, autostart: domain.autostart, kvm: true, numa_nodes: numa_nodes)
    end

    def change_vm_config(name : String, change : HostTypes::VmConfigChange) : HostTypes::VmConfig
      domain = fetch(name)
      change.cpu_mode.try do |mode|
        raise Error.new("the cpu mode has to be host-model or host-passthrough") unless HostTypes::CPU_MODES.includes?(mode)
        domain.cpu_mode = mode
      end
      change.watchdog.try { |on| domain.watchdog = on }
      change.return_memory.try { |on| domain.return_memory = on }
      change.autostart.try { |on| domain.autostart = on }
      change.numa.try do |pin|
        pin.node.try { |id| raise Error.new("#{@name} has no NUMA node #{id}") if numa_nodes.none?(&.id.==(id)) }
        domain.numa = pin.anywhere? ? nil : pin
      end
      vm_config(name)
    end

    def fake_saved_setup(name : String, domain : FakeDomain) : HostTypes::VmSetup
      targets = @fake.mutex.synchronize { @fake.data_disks[name]?.try(&.values.map(&.target)) || [] of String }
      domain.saved_setup(targets, numa_nodes)
    end

    def make_older_setup(name : String) : Nil
      fetch(name).older_setup = true
    end
  end
end
