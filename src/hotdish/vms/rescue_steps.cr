require "./guest_os"
require "./iso_installs"

module Hotdish
  module VMs
    module RescueSteps
      RESCUE_USER  = "rescue"
      RHEL_FAMILY  = Set{"almalinux", "rocky"}
      DEBIAN_STYLE = Set{"ubuntu", "debian"}

      record Steps,
        system : String,
        filesystem : String?,
        root : String?,
        mount : String?,
        boot : String?,
        efi : String?,
        check : String?,
        lvm : Bool,
        selinux : Bool do
        def known? : Bool
          !root.nil?
        end

        def chroot_lines : Array(String)
          lines = [] of String
          boot.try { |device| lines << "sudo mount #{device} /mnt/boot" }
          efi.try { |device| lines << "sudo mount #{device} /mnt/boot/efi" }
          lines << "for d in dev proc sys run; do sudo mount --bind /$d /mnt/$d; done"
          lines << "sudo chroot /mnt"
          lines
        end
      end

      def self.for(vm : VM) : Steps
        profile = GuestOs.profile_for(vm)
        return unknown(vm) unless profile
        family = profile.family
        if DEBIAN_STYLE.includes?(family)
          major = profile.version.split('.').first.to_i? || 0
          boot = family == "ubuntu" && major >= 24 ? "/dev/vdb16" : nil
          Steps.new(profile.label, "ext4", "/dev/vdb1", "sudo mount /dev/vdb1 /mnt", boot, "/dev/vdb15", "sudo fsck -f /dev/vdb1", false, false)
        elsif RHEL_FAMILY.includes?(family)
          arm = arm?(vm)
          root, boot, efi = arm ? {"/dev/vdb3", "/dev/vdb2", "/dev/vdb1"} : {"/dev/vdb4", "/dev/vdb3", "/dev/vdb2"}
          Steps.new(profile.label, "xfs", root, "sudo mount #{root} /mnt", boot, efi, "sudo xfs_repair #{root}", true, true)
        elsif family == "fedora"
          arm = arm?(vm)
          root, efi = arm ? {"/dev/vdb2", "/dev/vdb1"} : {"/dev/vdb3", "/dev/vdb2"}
          Steps.new(profile.label, "btrfs", root, "sudo mount -o subvol=root #{root} /mnt", "-o subvol=boot #{root}", efi, "sudo btrfs check --readonly #{root}", false, true)
        else
          unknown(vm)
        end
      end

      def self.arm?(vm : VM) : Bool
        arch = Images.find?(vm.image_id).try(&.arch) || "amd64"
        arch == "arm64" || arch == "aarch64"
      end

      def self.unknown(vm : VM) : Steps
        system = GuestOs.iso?(vm) ? "a system installed from an ISO" : "an operating system Hot Dish doesn't know"
        Steps.new(system, nil, nil, nil, nil, nil, nil, true, false)
      end

      def self.refusal(vm : VM) : String?
        return nil unless GuestOs.iso?(vm)
        install = IsoInstalls.find?(vm.id)
        return nil unless install
        if install.windows
          return "#{vm.name} runs Windows, and the rescue system is Linux, which can't repair a Windows disk. Use the VNC console and Windows' recovery options instead"
        end
        if install.osinfo.starts_with?("freebsd")
          return "#{vm.name} runs FreeBSD, and the rescue system is Linux, which can't repair a FreeBSD disk safely. Use the VNC console and boot FreeBSD into single-user mode instead"
        end
        nil
      end

      def self.login(vm : VM) : String
        vm.username.presence || RESCUE_USER
      end
    end
  end
end
