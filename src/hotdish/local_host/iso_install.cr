require "xml"
require "../host/iso_types"
require "./virsh"
require "./virt_install"

module Hotdish
  class LocalHost < Host
    module IsoInstall
      SECURE_BOOT = "uefi,firmware.feature0.name=secure-boot,firmware.feature0.enabled=yes,firmware.feature1.name=enrolled-keys,firmware.feature1.enabled=yes"
      PLAIN_UEFI  = "uefi,firmware.feature0.name=secure-boot,firmware.feature0.enabled=no"
      HYPERV      = "hyperv.relaxed.state=on,hyperv.vapic.state=on,hyperv.spinlocks.state=on,hyperv.spinlocks.retries=8191,hyperv.vpindex.state=on,hyperv.synic.state=on,hyperv.stimer.state=on,hyperv.frequencies.state=on"

      def self.args(spec : HostTypes::IsoInstallSpec, arch : String, virt_type : String, disk_path : String, iso_path : String, drivers_path : String?, console_log_path : String) : Array(String)
        arm = VirtInstall.arm?(arch)
        virtio = !spec.windows || !drivers_path.nil?
        disk_bus = virtio ? "virtio" : "sata"
        nic_model = virtio ? "virtio" : "e1000e"
        args = [
          "--connect", Virsh::CONNECT_URI,
          "--name", spec.name,
          "--memory", spec.ram_mb.to_s,
          "--vcpus", spec.vcpus.to_s,
          "--import",
          "--disk", "path=#{disk_path},format=qcow2,bus=#{disk_bus},boot.order=2",
          "--disk", "path=#{iso_path},device=cdrom,readonly=on,boot.order=1",
        ]
        drivers_path.try { |path| args.concat(["--disk", "path=#{path},device=cdrom,readonly=on"]) }
        args.concat([
          "--osinfo", spec.osinfo,
          "--virt-type", virt_type,
          "--cpu", VirtInstall.cpu_mode(virt_type, spec.cpu_mode),
        ])
        if arm || spec.firmware == "uefi"
          secure = spec.windows && !arm
          args.concat(["--boot", secure ? SECURE_BOOT : PLAIN_UEFI])
        end
        if spec.windows && !arm
          args.concat(["--features", HYPERV, "--clock", "offset=localtime,hypervclock_present=yes"])
        end
        if spec.tpm
          args.concat(["--tpm", arm ? "backend.type=emulator,backend.version=2.0,model=tpm-tis" : "backend.type=emulator,backend.version=2.0,model=tpm-crb"])
        end
        args.concat([
          "--network", "bridge=#{spec.network.bridge},mac=#{spec.network.mac.downcase},model=#{nic_model}",
          "--graphics", "vnc,listen=127.0.0.1",
          "--serial", "pty,log.file=#{console_log_path}",
          "--channel", "unix,target.type=virtio,target.name=org.qemu.guest_agent.0",
          "--memballoon", "model=virtio,stats.period=5",
          "--noautoconsole",
          "--autostart",
        ])
        args.concat(["--xml", "./devices/memballoon/@#{Tuning::FREE_PAGE_REPORTING}=on"]) if spec.return_memory
        args.concat(["--video", "virtio", "--input", "tablet,bus=usb", "--input", "keyboard,bus=usb"]) if arm
        args
      end

      def self.fallback_osinfo(wanted : String, known : Set(String)) : String
        return known.includes?("generic") ? "generic" : "detect=on,require=off" if wanted == "generic"
        candidates = if wanted.starts_with?("win")
                       %w(win11 win10 win2k22 win2k19 win2k16)
                     elsif wanted.starts_with?("freebsd")
                       %w(freebsd14.0 freebsd13.1 freebsd13.0)
                     else
                       %w(linux2024 linux2022 linux2020 linux2018 linux2016)
                     end
        candidates.find { |id| known.includes?(id) } || (known.includes?("generic") ? "generic" : "detect=on,require=off")
      end

      def self.ejected(xml : String) : {String, Array(String)}
        doc = XML.parse(xml)
        ejected = [] of String
        doc.xpath_nodes("/domain/devices/disk").each do |disk|
          device = disk["device"]? || "disk"
          disk.children.select { |child| child.element? && child.name == "boot" }.each(&.unlink)
          if device == "cdrom"
            disk.children.select { |child| child.element? && child.name == "source" }.each do |source|
              source["file"]?.try { |file| ejected << file }
              source.unlink
            end
          end
        end
        doc.xpath_nodes("/domain/devices/interface/boot").each(&.unlink)
        os = doc.xpath_node("/domain/os")
        os.try { |node| node.children.select { |child| child.element? && child.name == "boot" }.each(&.unlink) }
        {doc.to_xml, ejected}
      end
    end
  end
end
