require "../host"
require "./disk_inventory"
require "./host_sampler"
require "./hardware"
require "./domain_sampler"
require "./virsh"
require "./parsers"

module Hotdish
  class LocalHost < Host
    class Inventory
      ONLINE_CACHE = 5.seconds
      property kvm_device : String = "/dev/kvm"
      property os_release_path : String = "/etc/os-release"
      property kernel_modules_dir : String = "/lib/modules"
      getter proc_root : String = "/proc"
      getter host_sampler : HostSampler = HostSampler.new
      getter hardware_probe : HardwareProbe = HardwareProbe.new
      getter domain_sampler : DomainSampler = DomainSampler.new
      @online = false
      @online_checked_at : Time::Instant? = nil
      @online_mutex = Mutex.new

      def initialize(@name : String, @disks : DiskInventory)
      end

      def proc_root=(value : String) : String
        @proc_root = value
        host_sampler.proc_root = value
        hardware_probe.proc_root = value
        value
      end

      def resolve_virt_type(value : String) : String
        case value
        when "kvm", "qemu" then value
        when "auto", ""    then File.exists?(kvm_device) ? "kvm" : "qemu"
        else                    raise Error.new("#{value} isn't a virt type, use kvm, qemu or auto")
        end
      end

      def online? : Bool
        @online_mutex.synchronize do
          checked = @online_checked_at
          return @online if checked && Time.instant - checked < ONLINE_CACHE
        end
        reachable = Virsh.run(["uri"], timeout: Virsh::QUICK).success?
        @online_mutex.synchronize do
          @online = reachable
          @online_checked_at = Time.instant
        end
        reachable
      end

      def list_domains : Array(HostTypes::DomainInfo)
        names = Parsers::DomainList.parse(Virsh.run!(["list", "--all", "--name"], timeout: Virsh::QUICK).stdout)
        names.compact_map { |name| domain(name) }
      end

      def domain(name : String) : HostTypes::DomainInfo?
        result = Virsh.run(["dominfo", name], timeout: Virsh::QUICK)
        unless result.success?
          return if Virsh.not_found?(result.stderr)
          raise Virsh.failure(result)
        end
        info = Parsers::Dominfo.parse(result.stdout)
        macs = Parsers::Domiflist.macs(Virsh.run(["domiflist", name], timeout: Virsh::QUICK).stdout)
        Parsers::Dominfo.to_domain_info(info, macs)
      end

      def adopt_info(name : String) : HostTypes::DomainInfo
        domain(name) || raise NotFound.new("no VM named #{name} on #{@name}")
      end

      def host_stats : HostTypes::HostStats
        host_sampler.sample(libvirtd_up?)
      end

      def domain_stats : Array(HostTypes::DomainStats)
        args = ["domstats", "--raw", "--state", "--cpu-total", "--balloon", "--vcpu", "--interface", "--block"]
        domain_sampler.sample(Virsh.run!(args, timeout: Virsh::QUICK).stdout)
      end

      def capacity : HostTypes::Capacity
        storage_total, storage_free = @disks.disk_sizes(Paths.host)
        _, scratch_free = @disks.disk_sizes(Paths.scratch)
        memory = Parsers::ProcFs.memory(File.read(File.join(proc_root, "meminfo")))
        domains = list_domains
        HostTypes::Capacity.new(
          storage_path: Paths.host,
          disk_total_bytes: storage_total,
          disk_free_bytes: storage_free,
          disk_allocated_virtual_bytes: domains.sum(0_i64) { |info| @disks.allocated_virtual_bytes(info.name) },
          memory_total_mb: memory.total_kb // 1024,
          memory_allocated_mb: domains.sum(0_i64, &.max_memory_kb) // 1024,
          cpu_count: cpu_count,
          vcpus_allocated: domains.sum(0, &.vcpus),
          scratch_free_bytes: scratch_free,
          cpu_model: read_fact { Parsers::HostFacts.cpu_model(File.read(File.join(proc_root, "cpuinfo"))) },
          os_name: read_fact { Parsers::HostFacts.os_name(File.read(os_release_path)) },
          kernel_running: read_fact { File.read(File.join(proc_root, "sys", "kernel", "osrelease")).strip.presence },
          kernel_installed: read_fact { Parsers::HostFacts.newest_kernel(Dir.children(kernel_modules_dir)) }
        )
      end

      def hardware : HostTypes::Hardware?
        hardware_probe.kvm_device = kvm_device
        hardware_probe.probe
      end

      private def read_fact(& : -> String?) : String?
        yield
      rescue File::Error
        nil
      end

      def domain_up?(name : String) : Bool
        result = Virsh.run(["domstate", name], timeout: Virsh::QUICK)
        return false unless result.success?
        state = HostTypes::DomainState.from_virsh(result.stdout)
        state.up? || state.paused?
      end

      private def libvirtd_up? : Bool
        return true if Shell.run("systemctl", ["is-active", "libvirtd"], timeout: Virsh::QUICK).stdout.strip == "active"
        online?
      end

      private def cpu_count : Int32
        Shell.run("nproc", timeout: Virsh::QUICK).stdout.strip.to_i? || System.cpu_count.to_i
      end
    end
  end
end
