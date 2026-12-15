require "../host"
require "../paths"

module Hotdish
  class LocalHost < Host
    module VirtInstall
      ARM_ARCHITECTURES = Set{"arm64", "aarch64"}

      def self.arm?(arch : String) : Bool
        ARM_ARCHITECTURES.includes?(arch.downcase)
      end

      CPU_MODES = HostTypes::CPU_MODES

      def self.cpu_mode(virt_type : String, requested : String) : String
        raise Error.new("the cpu mode is #{requested.inspect}, but it has to be host-model or host-passthrough") unless CPU_MODES.includes?(requested)
        virt_type == "kvm" ? requested : "max"
      end

      def self.panic_model(arch : String) : String
        arm?(arch) ? "pvpanic" : "isa"
      end

      def self.args(spec : HostTypes::ProvisionSpec, virt_type : String, disk_path : String, seed_path : String, console_log_path : String, numa : HostTypes::NumaNode? = nil) : Array(String)
        args = [
          "--connect", Virsh::CONNECT_URI,
          "--name", spec.name,
          "--memory", spec.ram_mb.to_s,
          "--vcpus", spec.vcpus.to_s,
          "--import",
          "--disk", "path=#{disk_path},format=qcow2,bus=virtio,discard=unmap,detect_zeroes=unmap#{spec.data_disks.empty? ? "" : ",target.dev=vda"}",
          "--controller", "type=scsi,model=virtio-scsi",
          "--disk", "path=#{seed_path},device=cdrom,bus=scsi",
          "--osinfo", spec.image.osinfo,
          "--virt-type", virt_type,
          "--cpu", cpu_mode(virt_type, spec.cpu_mode),
        ]
        spec.data_disks.each do |disk|
          args.concat(["--disk", "path=#{DiskPlaces.path(spec.name, Paths.data_disk(spec.name, disk.name))},format=qcow2,bus=virtio,discard=unmap,target.dev=#{disk.target},serial=#{disk.name}"])
        end
        args.concat(["--boot", "uefi"]) if arm?(spec.image.arch) || spec.image.uefi
        args.concat([
          "--network", "bridge=#{spec.network.bridge},mac=#{spec.network.mac.downcase},model=virtio",
          "--graphics", "vnc,listen=127.0.0.1",
          "--serial", "pty,log.file=#{console_log_path}",
          "--channel", "unix,target.type=virtio,target.name=org.qemu.guest_agent.0",
          "--memballoon", "model=virtio,stats.period=5",
          "--rng", "/dev/urandom",
          "--xml", "./cputune/shares=#{HostTypes.cpu_shares(spec.vcpus)}",
          "--panic", "model=#{panic_model(spec.image.arch)}",
          "--events", "on_crash=restart",
          "--noautoconsole",
          "--autostart",
        ])
        args.concat(["--xml", "./devices/memballoon/@#{Tuning::FREE_PAGE_REPORTING}=on"]) if spec.return_memory
        args.concat(["--watchdog", "i6300esb,action=reset"]) if spec.watchdog
        args.concat(numa_args(numa, spec.numa.try(&.strict) || false)) if numa
        args
      end

      def self.numa_args(node : HostTypes::NumaNode, strict : Bool) : Array(String)
        [
          "--xml", "./vcpu/@placement=static",
          "--xml", "./vcpu/@cpuset=#{node.cpus}",
          "--xml", "./cputune/emulatorpin/@cpuset=#{node.cpus}",
          "--xml", "./numatune/memory/@mode=#{strict ? "strict" : "preferred"}",
          "--xml", "./numatune/memory/@nodeset=#{node.id}",
        ]
      end
    end
  end
end
