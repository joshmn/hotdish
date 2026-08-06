require "../host"

module Hotdish
  class LocalHost < Host
    module VirtInstall
      ARM_ARCHITECTURES = Set{"arm64", "aarch64"}

      def self.arm?(arch : String) : Bool
        ARM_ARCHITECTURES.includes?(arch.downcase)
      end

      def self.cpu_mode(virt_type : String) : String
        virt_type == "kvm" ? "host-model" : "max"
      end

      def self.args(spec : HostTypes::ProvisionSpec, virt_type : String, disk_path : String, seed_path : String, console_log_path : String) : Array(String)
        args = [
          "--connect", Virsh::CONNECT_URI,
          "--name", spec.name,
          "--memory", spec.ram_mb.to_s,
          "--vcpus", spec.vcpus.to_s,
          "--import",
          "--disk", "path=#{disk_path},format=qcow2,bus=virtio,discard=unmap,detect_zeroes=unmap",
          "--disk", "path=#{seed_path},device=cdrom",
          "--osinfo", spec.image.osinfo,
          "--virt-type", virt_type,
          "--cpu", cpu_mode(virt_type),
        ]
        args.concat(["--boot", "uefi"]) if arm?(spec.image.arch)
        args.concat([
          "--network", "bridge=#{spec.network.bridge},mac=#{spec.network.mac.downcase},model=virtio",
          "--graphics", "vnc,listen=127.0.0.1",
          "--serial", "pty,log.file=#{console_log_path}",
          "--channel", "unix,target.type=virtio,target.name=org.qemu.guest_agent.0",
          "--memballoon", "model=virtio,stats.period=5",
          "--rng", "/dev/urandom",
          "--xml", "./cputune/shares=#{HostTypes.cpu_shares(spec.vcpus)}",
          "--noautoconsole",
          "--autostart",
        ])
        args
      end
    end
  end
end
