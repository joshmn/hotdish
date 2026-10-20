require "ecr"
require "json"
require "socket"
require "../host"
require "../os_profiles"
require "../data_disk_names"

module Hotdish
  class LocalHost < Host
    module CloudInit
      class Error < Host::Error
      end

      alias Rendered = {user_data: String, meta_data: String, network_config: String}

      NAME_PATTERN     = /\A[a-z][a-z0-9-]{0,62}\z/
      USERNAME_PATTERN = /\A[a-z_][a-z0-9_-]{0,31}\z/
      PACKAGE_PATTERN  = /\A[a-z0-9][a-z0-9+.\-]*\z/
      GROUP_PATTERN    = /\A[a-z_][a-z0-9_-]{0,31}\z/
      SERVICE_PATTERN  = /\A[a-zA-Z0-9][a-zA-Z0-9@._-]{0,63}\z/

      UNLOCK_GUEST_AGENT = <<-'SH'
        if [ -f /etc/sysconfig/qemu-ga ]; then sed -i -E 's/^(FILTER_RPC_ARGS|BLACKLIST_RPC)=/# hotdish: &/' /etc/sysconfig/qemu-ga; fi
        if command -v selinuxenabled >/dev/null 2>&1 && selinuxenabled && command -v semodule >/dev/null 2>&1; then
          if ! semodule -l | grep -qx hotdish_qga; then printf '(typepermissive virt_qemu_ga_t)\n' > /run/hotdish_qga.cil && semodule -i /run/hotdish_qga.cil; rm -f /run/hotdish_qga.cil; fi
        fi
        systemctl try-restart qemu-guest-agent
        touch /run/hotdish-qga-ready
        SH

      GUEST_AGENT_READY = "/run/hotdish-qga-ready"

      PASSWORD_HASH_PATTERN = /\A\$(?:6|5|y)\$[.\/0-9A-Za-z$=]{20,240}\z/

      module Quoting
        def quote(value : String) : String
          value.to_json
        end
      end

      class UserData
        include Quoting

        getter name : String
        getter username : String
        getter ssh_keys : Array(String)
        getter guest_agent_package : String
        getter password_hash : String?
        getter ssh_password : Bool
        getter watchdog : Bool
        getter guest_agent_service : String
        getter admin_group : String
        getter unlock_guest_agent : Bool
        getter data_mounts : Array(String)

        WATCHDOG_CONFIG = "[Manager]\nRuntimeWatchdogSec=30s\nRebootWatchdogSec=2min\n"

        WATCHDOG_SCRIPT = <<-SH
          #!/bin/sh
          modprobe i6300esb 2>/dev/null && exit 0
          os_id=
          if [ -r /etc/os-release ]; then os_id=$(. /etc/os-release && echo "$ID"); fi
          if [ "$os_id" = ubuntu ] && command -v apt-get >/dev/null 2>&1; then
            DEBIAN_FRONTEND=noninteractive apt-get install -y -q -o DPkg::Lock::Timeout=600 "linux-modules-extra-$(uname -r)" || true
          elif command -v dnf >/dev/null 2>&1; then
            dnf install -y -q "kernel-modules-$(uname -r)" || true
          fi
          modprobe i6300esb 2>/dev/null || true
          exit 0

          SH

        WATCHDOG_UNIT = <<-UNIT
          [Unit]
          Description=Hot Dish watchdog driver
          Wants=network-online.target
          After=network-online.target

          [Service]
          Type=oneshot
          ExecStart=/usr/local/sbin/hotdish-watchdog
          TimeoutStartSec=15min

          [Install]
          WantedBy=multi-user.target

          UNIT

        def initialize(@name : String, @username : String, @ssh_keys : Array(String), @guest_agent_package : String, @password_hash : String? = nil, @ssh_password : Bool = false, @watchdog : Bool = false,
                       @guest_agent_service : String = "qemu-guest-agent", @admin_group : String = "sudo", @unlock_guest_agent : Bool = false,
                       @data_mounts : Array(String) = [] of String)
        end

        def watchdog_config : String
          WATCHDOG_CONFIG
        end

        def watchdog_script : String
          WATCHDOG_SCRIPT
        end

        def watchdog_unit : String
          WATCHDOG_UNIT
        end

        ECR.def_to_s "#{__DIR__}/../../templates/ubuntu/user-data.ecr"
      end

      class MetaData
        include Quoting

        getter name : String
        getter instance_id : String

        def initialize(@name : String, @instance_id : String)
        end

        ECR.def_to_s "#{__DIR__}/../../templates/ubuntu/meta-data.ecr"
      end

      class NetworkConfig
        include Quoting

        getter mac : String
        getter entries : Array(HostTypes::AddressSpec)
        getter netplan : Bool

        def initialize(@mac : String, @entries : Array(HostTypes::AddressSpec), @netplan : Bool = true)
        end

        def initialize(mac : String, address : String, prefix : Int32, gateway : String, dns : Array(String), on_link : Bool = false, netplan : Bool = true)
          initialize(mac, [HostTypes::AddressSpec.new(address, prefix, gateway, dns, on_link)], netplan)
        end

        def ipv6? : Bool
          entries.any?(&.ipv6?)
        end

        def default_route(entry : HostTypes::AddressSpec) : String
          return "default" if netplan
          quote(entry.ipv6? ? "::/0" : "0.0.0.0/0")
        end

        def dns : Array(String)
          entries.flat_map(&.dns).uniq
        end

        ECR.def_to_s "#{__DIR__}/../../templates/ubuntu/network-config.ecr"
      end

      FAMILIES = OsProfiles.all.map(&.family).to_set

      def self.render(spec : HostTypes::ProvisionSpec) : Rendered
        validate(spec)
        keys = (spec.ssh_keys + [spec.hotdish_public_key]).map(&.strip).reject(&.empty?).uniq
        network = spec.network
        image = spec.image
        mac = network.mac.downcase
        {
          user_data:      UserData.new(spec.name, spec.username, keys, image.guest_agent_package, spec.password_hash.presence, spec.ssh_password, spec.watchdog, image.guest_agent_service, image.admin_group, image.unlock_guest_agent, data_mounts(spec)).to_s,
          meta_data:      MetaData.new(spec.name, "hotdish-#{spec.name}-#{mac.delete(':')}").to_s,
          network_config: NetworkConfig.new(mac, network.entries, image.network_renderer != OsProfiles::NETWORK_MANAGER).to_s,
        }
      end

      def self.data_mounts(spec : HostTypes::ProvisionSpec) : Array(String)
        spec.data_disks.select(&.formatted).map do |disk|
          raise Error.new(DataDiskNames::RULES) unless DataDiskNames.valid?(disk.name)
          DataDiskNames.remount_script(disk.name)
        end
      end

      private def self.family(address : String) : Socket::Family?
        return unless Socket::IPAddress.valid?(address)
        Socket::IPAddress.new(address, 0).family
      rescue Socket::Error
        nil
      end

      private def self.validate_network(network : HostTypes::NetworkSpec) : Nil
        network.entries.each do |entry|
          address_family = family(entry.address) || raise Error.new("#{entry.address} isn't a valid address")
          family(entry.gateway) || raise Error.new("#{entry.gateway} isn't a valid gateway address")
          limit = address_family.inet6? ? 128 : 32
          raise Error.new("#{entry.prefix} isn't a valid prefix length for #{entry.address}") unless (1..limit).includes?(entry.prefix)
          entry.dns.each { |server| family(server) || raise Error.new("#{server} isn't a valid dns server address") }
        end
        if (extra = network.ipv6) && !extra.ipv6?
          raise Error.new("#{extra.address} was given as the ipv6 address but isn't an ipv6 address")
        end
      end

      private def self.validate(spec : HostTypes::ProvisionSpec) : Nil
        family = spec.image.family
        raise Error.new("Hot Dish has no cloud-init templates for the #{family} image family") unless FAMILIES.includes?(family)
        raise Error.new("#{spec.name} isn't a valid VM name") unless NAME_PATTERN.matches?(spec.name)
        raise Error.new("#{spec.username} isn't a valid username") unless USERNAME_PATTERN.matches?(spec.username)
        raise Error.new("#{spec.image.guest_agent_package} isn't a valid guest agent package name") unless PACKAGE_PATTERN.matches?(spec.image.guest_agent_package)
        raise Error.new("#{spec.image.guest_agent_service} isn't a valid guest agent service name") unless SERVICE_PATTERN.matches?(spec.image.guest_agent_service)
        raise Error.new("#{spec.image.admin_group} isn't a valid admin group name") unless GROUP_PATTERN.matches?(spec.image.admin_group)
        raise Error.new("#{spec.network.mac} isn't a valid MAC address") unless spec.network.mac.matches?(/\A(?:[0-9a-f]{2}:){5}[0-9a-f]{2}\z/i)
        validate_network(spec.network)
        raise Error.new("the VM needs at least one ssh key") if (spec.ssh_keys + [spec.hotdish_public_key]).all?(&.strip.empty?)
        validate_password(spec)
      end

      private def self.validate_password(spec : HostTypes::ProvisionSpec) : Nil
        hash = spec.password_hash.presence
        raise Error.new("ssh with a password is on, but the VM has no password set") if spec.ssh_password && hash.nil?
        return unless hash
        raise Error.new("the password hash isn't a crypt hash (it should start with $6$, $5$ or $y$)") unless PASSWORD_HASH_PATTERN.matches?(hash)
      end
    end
  end
end
