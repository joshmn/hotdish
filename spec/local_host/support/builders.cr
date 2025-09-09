require "../../spec_helper"

module SpecSupport
  module Builders
    def self.image(arch : String = "arm64", family : String = "ubuntu") : Hotdish::HostTypes::ImageSpec
      Hotdish::HostTypes::ImageSpec.new(
        name: "ubuntu-24.04",
        path: File.join(Hotdish::Paths.images, "ubuntu-24.04-server-cloudimg-#{arch}.img"),
        osinfo: "ubuntu24.04",
        family: family,
        arch: arch,
        username: "ubuntu",
        guest_agent_package: "qemu-guest-agent"
      )
    end

    def self.network(address : String = "10.77.0.10", prefix : Int32 = 24, gateway : String = "10.77.0.1", on_link : Bool = false) : Hotdish::HostTypes::NetworkSpec
      Hotdish::HostTypes::NetworkSpec.new(
        bridge: "br0",
        mac: "52:54:00:AA:BB:10",
        address: address,
        prefix: prefix,
        gateway: gateway,
        dns: ["1.1.1.1", "9.9.9.9"],
        on_link: on_link
      )
    end

    def self.spec(
      name : String = "web01",
      arch : String = "arm64",
      virt_type : String = "qemu",
      scripts : Array(Hotdish::HostTypes::StartupScript) = [] of Hotdish::HostTypes::StartupScript,
      tailscale_key : String? = nil,
      ssh_keys : Array(String) = ["ssh-ed25519 AAAAuser user@laptop"],
      network : Hotdish::HostTypes::NetworkSpec = self.network,
    ) : Hotdish::HostTypes::ProvisionSpec
      Hotdish::HostTypes::ProvisionSpec.new(
        name: name,
        vcpus: 2,
        ram_mb: 2048_i64,
        disk_gb: 20_i64,
        image: image(arch),
        network: network,
        username: "ubuntu",
        ssh_keys: ssh_keys,
        hotdish_public_key: "ssh-ed25519 AAAAhotdish hotdish@panel",
        tailscale_auth_key: tailscale_key,
        startup_scripts: scripts,
        virt_type: virt_type
      )
    end
  end
end
