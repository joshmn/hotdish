require "json"

module Hotdish
  module OsProfiles
    NETPLAN         = "netplan"
    NETWORK_MANAGER = "networkmanager"
    UFW             = "ufw"
    FIREWALLD       = "firewalld"
    DEFAULT_ID      = "ubuntu-24.04"
    ARM_SUFFIX      = "-arm64"

    record Download, url : String, checksum_url : String do
      include JSON::Serializable
    end

    record Profile,
      id : String,
      family : String,
      family_label : String,
      version : String,
      label : String,
      osinfo : String,
      osinfo_fallback : String,
      default_user : String,
      admin_group : String,
      guest_agent_package : String,
      guest_agent_service : String,
      unlock_guest_agent : Bool,
      network : String,
      firewall : String,
      packages : String,
      uefi : Bool,
      downloads : Hash(String, Download) do
      include JSON::Serializable

      def netplan? : Bool
        network == NETPLAN
      end

      def network_manager? : Bool
        network == NETWORK_MANAGER
      end

      def firewalld? : Bool
        firewall == FIREWALLD
      end

      def arches : Array(String)
        downloads.keys
      end

      def image_name(arch : String) : String
        arch == "arm64" ? "#{id}#{ARM_SUFFIX}" : id
      end
    end

    ALL = [
      Profile.new(
        id: "ubuntu-24.04", family: "ubuntu", family_label: "Ubuntu", version: "24.04", label: "Ubuntu 24.04 LTS",
        osinfo: "ubuntu24.04", osinfo_fallback: "linux2022", default_user: "ubuntu", admin_group: "sudo",
        guest_agent_package: "qemu-guest-agent", guest_agent_service: "qemu-guest-agent", unlock_guest_agent: false,
        network: NETPLAN, firewall: UFW, packages: "apt", uefi: false,
        downloads: {
          "amd64" => Download.new("https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img", "https://cloud-images.ubuntu.com/noble/current/SHA256SUMS"),
          "arm64" => Download.new("https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-arm64.img", "https://cloud-images.ubuntu.com/noble/current/SHA256SUMS"),
        }
      ),
      Profile.new(
        id: "ubuntu-22.04", family: "ubuntu", family_label: "Ubuntu", version: "22.04", label: "Ubuntu 22.04 LTS",
        osinfo: "ubuntu22.04", osinfo_fallback: "linux2022", default_user: "ubuntu", admin_group: "sudo",
        guest_agent_package: "qemu-guest-agent", guest_agent_service: "qemu-guest-agent", unlock_guest_agent: false,
        network: NETPLAN, firewall: UFW, packages: "apt", uefi: false,
        downloads: {
          "amd64" => Download.new("https://cloud-images.ubuntu.com/jammy/current/jammy-server-cloudimg-amd64.img", "https://cloud-images.ubuntu.com/jammy/current/SHA256SUMS"),
          "arm64" => Download.new("https://cloud-images.ubuntu.com/jammy/current/jammy-server-cloudimg-arm64.img", "https://cloud-images.ubuntu.com/jammy/current/SHA256SUMS"),
        }
      ),
      Profile.new(
        id: "debian-13", family: "debian", family_label: "Debian", version: "13", label: "Debian 13 (trixie)",
        osinfo: "debian13", osinfo_fallback: "linux2022", default_user: "debian", admin_group: "sudo",
        guest_agent_package: "qemu-guest-agent", guest_agent_service: "qemu-guest-agent", unlock_guest_agent: false,
        network: NETPLAN, firewall: UFW, packages: "apt", uefi: false,
        downloads: {
          "amd64" => Download.new("https://cloud.debian.org/images/cloud/trixie/latest/debian-13-genericcloud-amd64.qcow2", "https://cloud.debian.org/images/cloud/trixie/latest/SHA512SUMS"),
          "arm64" => Download.new("https://cloud.debian.org/images/cloud/trixie/latest/debian-13-genericcloud-arm64.qcow2", "https://cloud.debian.org/images/cloud/trixie/latest/SHA512SUMS"),
        }
      ),
      Profile.new(
        id: "debian-12", family: "debian", family_label: "Debian", version: "12", label: "Debian 12 (bookworm)",
        osinfo: "debian12", osinfo_fallback: "linux2022", default_user: "debian", admin_group: "sudo",
        guest_agent_package: "qemu-guest-agent", guest_agent_service: "qemu-guest-agent", unlock_guest_agent: false,
        network: NETPLAN, firewall: UFW, packages: "apt", uefi: false,
        downloads: {
          "amd64" => Download.new("https://cloud.debian.org/images/cloud/bookworm/latest/debian-12-genericcloud-amd64.qcow2", "https://cloud.debian.org/images/cloud/bookworm/latest/SHA512SUMS"),
          "arm64" => Download.new("https://cloud.debian.org/images/cloud/bookworm/latest/debian-12-genericcloud-arm64.qcow2", "https://cloud.debian.org/images/cloud/bookworm/latest/SHA512SUMS"),
        }
      ),
      Profile.new(
        id: "almalinux-10", family: "almalinux", family_label: "AlmaLinux", version: "10", label: "AlmaLinux 10",
        osinfo: "almalinux10", osinfo_fallback: "linux2022", default_user: "almalinux", admin_group: "wheel",
        guest_agent_package: "qemu-guest-agent", guest_agent_service: "qemu-guest-agent", unlock_guest_agent: true,
        network: NETWORK_MANAGER, firewall: FIREWALLD, packages: "dnf", uefi: false,
        downloads: {
          "amd64" => Download.new("https://repo.almalinux.org/almalinux/10/cloud/x86_64/images/AlmaLinux-10-GenericCloud-latest.x86_64.qcow2", "https://repo.almalinux.org/almalinux/10/cloud/x86_64/images/CHECKSUM"),
          "arm64" => Download.new("https://repo.almalinux.org/almalinux/10/cloud/aarch64/images/AlmaLinux-10-GenericCloud-latest.aarch64.qcow2", "https://repo.almalinux.org/almalinux/10/cloud/aarch64/images/CHECKSUM"),
        }
      ),
      Profile.new(
        id: "almalinux-9", family: "almalinux", family_label: "AlmaLinux", version: "9", label: "AlmaLinux 9",
        osinfo: "almalinux9", osinfo_fallback: "linux2022", default_user: "almalinux", admin_group: "wheel",
        guest_agent_package: "qemu-guest-agent", guest_agent_service: "qemu-guest-agent", unlock_guest_agent: true,
        network: NETWORK_MANAGER, firewall: FIREWALLD, packages: "dnf", uefi: false,
        downloads: {
          "amd64" => Download.new("https://repo.almalinux.org/almalinux/9/cloud/x86_64/images/AlmaLinux-9-GenericCloud-latest.x86_64.qcow2", "https://repo.almalinux.org/almalinux/9/cloud/x86_64/images/CHECKSUM"),
          "arm64" => Download.new("https://repo.almalinux.org/almalinux/9/cloud/aarch64/images/AlmaLinux-9-GenericCloud-latest.aarch64.qcow2", "https://repo.almalinux.org/almalinux/9/cloud/aarch64/images/CHECKSUM"),
        }
      ),
      Profile.new(
        id: "rocky-10", family: "rocky", family_label: "Rocky Linux", version: "10", label: "Rocky Linux 10",
        osinfo: "rocky10", osinfo_fallback: "rocky-unknown", default_user: "rocky", admin_group: "wheel",
        guest_agent_package: "qemu-guest-agent", guest_agent_service: "qemu-guest-agent", unlock_guest_agent: true,
        network: NETWORK_MANAGER, firewall: FIREWALLD, packages: "dnf", uefi: false,
        downloads: {
          "amd64" => Download.new("https://dl.rockylinux.org/pub/rocky/10/images/x86_64/Rocky-10-GenericCloud-Base.latest.x86_64.qcow2", "https://dl.rockylinux.org/pub/rocky/10/images/x86_64/CHECKSUM"),
          "arm64" => Download.new("https://dl.rockylinux.org/pub/rocky/10/images/aarch64/Rocky-10-GenericCloud-Base.latest.aarch64.qcow2", "https://dl.rockylinux.org/pub/rocky/10/images/aarch64/CHECKSUM"),
        }
      ),
      Profile.new(
        id: "rocky-9", family: "rocky", family_label: "Rocky Linux", version: "9", label: "Rocky Linux 9",
        osinfo: "rocky9", osinfo_fallback: "rocky-unknown", default_user: "rocky", admin_group: "wheel",
        guest_agent_package: "qemu-guest-agent", guest_agent_service: "qemu-guest-agent", unlock_guest_agent: true,
        network: NETWORK_MANAGER, firewall: FIREWALLD, packages: "dnf", uefi: false,
        downloads: {
          "amd64" => Download.new("https://dl.rockylinux.org/pub/rocky/9/images/x86_64/Rocky-9-GenericCloud-Base.latest.x86_64.qcow2", "https://dl.rockylinux.org/pub/rocky/9/images/x86_64/CHECKSUM"),
          "arm64" => Download.new("https://dl.rockylinux.org/pub/rocky/9/images/aarch64/Rocky-9-GenericCloud-Base.latest.aarch64.qcow2", "https://dl.rockylinux.org/pub/rocky/9/images/aarch64/CHECKSUM"),
        }
      ),
      Profile.new(
        id: "fedora-45", family: "fedora", family_label: "Fedora", version: "45", label: "Fedora 45",
        osinfo: "fedora45", osinfo_fallback: "fedora-unknown", default_user: "fedora", admin_group: "wheel",
        guest_agent_package: "qemu-guest-agent", guest_agent_service: "qemu-guest-agent", unlock_guest_agent: true,
        network: NETWORK_MANAGER, firewall: FIREWALLD, packages: "dnf", uefi: false,
        downloads: {
          "amd64" => Download.new("https://download.fedoraproject.org/pub/fedora/linux/releases/45/Cloud/x86_64/images/Fedora-Cloud-Base-Generic-45-1.4.x86_64.qcow2", "https://download.fedoraproject.org/pub/fedora/linux/releases/45/Cloud/x86_64/images/Fedora-Cloud-45-1.4-x86_64-CHECKSUM"),
          "arm64" => Download.new("https://download.fedoraproject.org/pub/fedora/linux/releases/45/Cloud/aarch64/images/Fedora-Cloud-Base-Generic-45-1.4.aarch64.qcow2", "https://download.fedoraproject.org/pub/fedora/linux/releases/45/Cloud/aarch64/images/Fedora-Cloud-45-1.4-aarch64-CHECKSUM"),
        }
      ),
    ]

    def self.all : Array(Profile)
      ALL
    end

    def self.find?(id : String) : Profile?
      ALL.find { |profile| profile.id == id }
    end

    def self.default : Profile
      find?(DEFAULT_ID).not_nil!
    end

    def self.id_for_image(name : String) : String
      name.ends_with?(ARM_SUFFIX) ? name.rchop(ARM_SUFFIX) : name
    end

    def self.for_image?(name : String) : Profile?
      find?(id_for_image(name))
    end

    def self.for_family?(family : String, version : String) : Profile?
      ALL.find { |profile| profile.family == family && profile.version == version }
    end

    def self.families : Array({String, String})
      ALL.map { |profile| {profile.family, profile.family_label} }.uniq
    end
  end
end
