module Hotdish
  module VMs
    class ImageProfile
      def profile_for(image : Image) : OsProfiles::Profile?
        OsProfiles.for_image?(image.name) || OsProfiles.for_family?(image.family, image.version)
      end

      def os_id_for(image : Image) : String
        return image.name if image.custom?
        profile_for(image).try(&.id) || OsProfiles.id_for_image(image.name)
      end

      def label_for(image : Image) : String
        return image.label.presence || image.name if image.custom?
        profile_for(image).try(&.label) || image.name
      end

      def arch_for(host : Host) : String
        host.arch
      end

      def username_for(image : Image) : String
        explicit = Settings.stored?("vm.username") ? Settings.string("vm.username").strip.presence : nil
        explicit || image.default_username
      end

      def disk_path(image : Image) : String
        return image.local_path if image.local_path.starts_with?('/')
        File.join(Paths.images, image.local_path.lchop("images/"))
      end

      def to_spec(image : Image) : HostTypes::ImageSpec
        profile = profile_for(image)
        HostTypes::ImageSpec.new(
          name: image.name,
          path: disk_path(image),
          osinfo: image.osinfo,
          family: image.family,
          arch: image.arch,
          username: username_for(image),
          guest_agent_package: image.guest_agent_package,
          os_id: profile.try(&.id) || "",
          admin_group: profile.try(&.admin_group) || "sudo",
          guest_agent_service: profile.try(&.guest_agent_service) || "qemu-guest-agent",
          unlock_guest_agent: profile.try(&.unlock_guest_agent) || false,
          network_renderer: profile.try(&.network) || OsProfiles::NETPLAN,
          osinfo_fallback: profile.try(&.osinfo_fallback) || "",
          uefi: profile.try(&.uefi) || false,
          source_url: image.source_url,
          checksum_url: image.checksum_url,
          checksum: image.checksum
        )
      end
    end
  end
end
