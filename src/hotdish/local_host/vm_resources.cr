require "../host"
require "./inventory"
require "./tuning"
require "./vm_config"
require "./traffic_control"

module Hotdish
  class LocalHost < Host
    class VMResources
      def initialize(@name : String, @inventory : Inventory)
      end

      def set_resources(name : String, vcpus : Int32?, ram_mb : Int64?) : Nil
        return unless vcpus || ram_mb
        args = ["dumpxml", "--inactive", name]
        args << "--security-info" if vcpus
        xml = Virsh.run!(args, timeout: Virsh::QUICK).stdout
        if vcpus
          raise Error.new("a VM needs at least 1 vCPU") if vcpus < 1
          set_vcpus(name, xml, vcpus)
          set_cpu_weight(name, vcpus)
        end
        if ram_mb
          raise Error.new("a VM needs at least 128 MB of memory") if ram_mb < 128
          kib = (ram_mb * 1024).to_s
          current_max_kb = Parsers::DomainXml.memory_kb(xml).try(&.maximum) || 0_i64
          if ram_mb * 1024 < current_max_kb
            Virsh.run!(["setmem", name, kib, "--config"])
            Virsh.run!(["setmaxmem", name, kib, "--config"])
          else
            Virsh.run!(["setmaxmem", name, kib, "--config"])
            Virsh.run!(["setmem", name, kib, "--config"])
          end
        end
      end

      private def set_vcpus(name : String, xml : String, vcpus : Int32) : Nil
        document = DomainDocument.parse(xml)
        current_max = Parsers::DomainXml.vcpus(document).try(&.maximum) || 0_i64
        if vcpus != current_max && (updated = Parsers::DomainXml.with_vcpu_topology(document, vcpus))
          Virsh.run!(["define", "/dev/stdin"], input: updated, timeout: Virsh::QUICK)
          return
        end
        args = ["setvcpus", name, vcpus.to_s, "--config"]
        Virsh.run!(args + ["--maximum"]) if vcpus > current_max
        Virsh.run!(args)
        Virsh.run!(args + ["--maximum"]) if vcpus < current_max
      end

      def vm_features(name : String) : HostTypes::VmFeatures
        inactive = Virsh.run!(["dumpxml", "--inactive", name], timeout: Virsh::QUICK).stdout
        live = @inventory.domain_up?(name) ? Virsh.run!(["dumpxml", name], timeout: Virsh::QUICK).stdout : nil
        Tuning.features(inactive, live)
      end

      def enable_vm_features(name : String) : HostTypes::VmFeatures
        inactive = Virsh.run!(["dumpxml", "--inactive", name], timeout: Virsh::QUICK).stdout
        before = Tuning.features(inactive, nil)
        unless before.discard && before.rng && before.crash_recovery
          Virsh.run!(["define", "/dev/stdin"], input: Tuning.upgrade(inactive), timeout: Virsh::QUICK)
        end
        set_cpu_weight(name, Tuning.vcpus(inactive)) unless before.cpu_weight
        vm_features(name)
      end

      def sets_vm_limits? : Bool
        true
      end

      def shaping : HostTypes::Shaping
        TrafficControl.check
      end

      def check_shaping!(limits : HostTypes::VmLimits?) : Nil
        return unless limits
        problem = shaping.problem(@name, limits)
        raise Error.new("#{problem}. Set that limit to 0. Disk limits still work") if problem
      end

      def set_vm_limits(name : String, mac : String, limits : HostTypes::VmLimits) : Nil
        raise Error.new("#{mac} isn't a valid MAC address") unless Parsers::Domiflist::MAC.matches?(mac)
        check_shaping!(limits)
        flags = @inventory.domain_up?(name) ? ["--live", "--config"] : ["--config"]
        rows = Parsers::Domblklist.parse(Virsh.run!(["domblklist", name, "--details"], timeout: Virsh::QUICK).stdout)
        target = Parsers::Domblklist.disk_target(rows, Paths.disk(name)) || raise Error.new("couldn't find the disk device of #{name}")
        disk = [
          "--read-bytes-sec", limits.read_bytes_per_second.to_s,
          "--write-bytes-sec", limits.write_bytes_per_second.to_s,
          "--read-iops-sec", limits.disk_read_iops.to_s,
          "--write-iops-sec", limits.disk_write_iops.to_s,
        ]
        tuned("the disk limits", Virsh.run(["blkdeviotune", name, target] + disk + flags))
        network = [
          "--inbound", Tuning.shaping(limits.net_in_mbit, limits.net_in_burst_mb),
          "--outbound", Tuning.shaping(limits.net_out_mbit, limits.net_out_burst_mb),
        ]
        tuned("the network limits", Virsh.run(["domiftune", name, mac.downcase] + network + flags))
      end

      private def tuned(what : String, result : Shell::Result) : Nil
        return if result.success?
        detail = result.stderr.strip.lines.reject(&.empty?)
        text = detail.join(" ")
        if text.includes?("tc ") || text.includes?("TC action") || text.includes?("talking to the kernel")
          raise Error.new("#{@name} couldn't set #{what} because its kernel is missing the traffic control modules (#{detail.last? || "tc failed"})")
        end
        raise Error.new("couldn't set #{what}: #{detail.last? || "virsh exited #{result.exit_code}"}")
      end

      def apply_new_limits(spec : HostTypes::ProvisionSpec, reporter : Jobs::Reporter) : Nil
        limits = spec.limits
        return if limits.nil? || limits.none?
        reporter.phase("setting speed limits")
        set_vm_limits(spec.name, spec.network.mac, limits)
      end

      def set_cpu_weight(name : String, vcpus : Int32) : Nil
        shares = "cpu_shares=#{HostTypes.cpu_shares(vcpus)}"
        Virsh.run!(["schedinfo", name, "--config", "--set", shares], timeout: Virsh::QUICK)
        Virsh.run!(["schedinfo", name, "--live", "--set", shares], timeout: Virsh::QUICK) if @inventory.domain_up?(name)
      end

      def vm_config(name : String) : HostTypes::VmConfig
        inactive = Virsh.run!(["dumpxml", "--inactive", name], timeout: Virsh::QUICK).stdout
        live = @inventory.domain_up?(name) ? Virsh.run!(["dumpxml", name], timeout: Virsh::QUICK).stdout : nil
        info = @inventory.domain(name) || raise NotFound.new("no domain named #{name}")
        HostTypes::VmConfig.new(
          saved: VmConfigXml.read(inactive),
          running: live.try { |text| VmConfigXml.read(text) },
          autostart: info.autostart,
          kvm: VmConfigXml.kvm?(inactive),
          numa_nodes: numa_nodes
        )
      end

      def numa_nodes : Array(HostTypes::NumaNode)
        @inventory.hardware_probe.numa_nodes
      end

      def change_vm_config(name : String, change : HostTypes::VmConfigChange) : HostTypes::VmConfig
        inactive = Virsh.run!(["dumpxml", "--inactive", name], timeout: Virsh::QUICK).stdout
        updated = inactive
        change.cpu_mode.try { |mode| updated = VmConfigXml.with_cpu_mode(updated, mode) }
        change.watchdog.try { |enabled| updated = VmConfigXml.with_watchdog(updated, enabled) }
        change.return_memory.try { |enabled| updated = VmConfigXml.with_return_memory(updated, enabled) }
        change.numa.try { |pin| updated = VmConfigXml.with_numa(updated, pin, numa_nodes) }
        Virsh.run!(["define", "/dev/stdin"], input: updated, timeout: Virsh::QUICK) unless updated == inactive
        change.autostart.try do |enabled|
          Virsh.run!(enabled ? ["autostart", name] : ["autostart", "--disable", name], timeout: Virsh::QUICK)
        end
        config = vm_config(name)
        if change.return_memory && !config.saved.return_memory
          raise Error.new("#{@name}'s libvirt dropped the setting to give freed memory back, so it's older than 6.9. Upgrade libvirt and QEMU on #{@name} to use it")
        end
        config
      end
    end
  end
end
