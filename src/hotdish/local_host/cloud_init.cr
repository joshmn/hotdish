require "ecr"
require "json"
require "socket"
require "../host"

module Hotdish
  class LocalHost < Host
    module CloudInit
      class Error < Host::Error
      end

      alias Rendered = {user_data: String, meta_data: String, network_config: String}

      NAME_PATTERN     = /\A[a-z][a-z0-9-]{0,62}\z/
      USERNAME_PATTERN = /\A[a-z_][a-z0-9_-]{0,31}\z/
      PACKAGE_PATTERN  = /\A[a-z0-9][a-z0-9+.\-]*\z/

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

        WATCHDOG_CONFIG = "[Manager]\nRuntimeWatchdogSec=30s\nRebootWatchdogSec=2min\n"

        WATCHDOG_SCRIPT = <<-SH
          #!/bin/sh
          modprobe i6300esb 2>/dev/null && exit 0
          DEBIAN_FRONTEND=noninteractive apt-get install -y -q -o DPkg::Lock::Timeout=600 "linux-modules-extra-$(uname -r)" || true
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

        def initialize(@name : String, @username : String, @ssh_keys : Array(String), @guest_agent_package : String, @password_hash : String? = nil, @ssh_password : Bool = false, @watchdog : Bool = false)
        end

        def guest_agent_service : String
          "qemu-guest-agent"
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
        getter address : String
        getter prefix : Int32
        getter gateway : String
        getter dns : Array(String)
        getter on_link : Bool

        def initialize(@mac : String, @address : String, @prefix : Int32, @gateway : String, @dns : Array(String), @on_link : Bool = false)
        end

        ECR.def_to_s "#{__DIR__}/../../templates/ubuntu/network-config.ecr"
      end

      FAMILIES = Set{"ubuntu"}

      def self.render(spec : HostTypes::ProvisionSpec) : Rendered
        validate(spec)
        keys = (spec.ssh_keys + [spec.hotdish_public_key]).map(&.strip).reject(&.empty?).uniq
        network = spec.network
        mac = network.mac.downcase
        {
          user_data:      UserData.new(spec.name, spec.username, keys, spec.image.guest_agent_package, spec.password_hash.presence, spec.ssh_password, spec.watchdog).to_s,
          meta_data:      MetaData.new(spec.name, "hotdish-#{spec.name}-#{mac.delete(':')}").to_s,
          network_config: NetworkConfig.new(mac, network.address, network.prefix, network.gateway, network.dns, network.on_link).to_s,
        }
      end

      private def self.family(address : String) : Socket::Family?
        return unless Socket::IPAddress.valid?(address)
        Socket::IPAddress.new(address, 0).family
      rescue Socket::Error
        nil
      end

      private def self.validate_network(network : HostTypes::NetworkSpec) : Nil
        address_family = family(network.address) || raise Error.new("invalid address #{network.address}")
        family(network.gateway) || raise Error.new("invalid gateway #{network.gateway}")
        limit = address_family.inet6? ? 128 : 32
        raise Error.new("invalid prefix #{network.prefix}") unless (1..limit).includes?(network.prefix)
        network.dns.each { |server| family(server) || raise Error.new("#{server} isn't a valid dns server address") }
      end

      private def self.validate(spec : HostTypes::ProvisionSpec) : Nil
        family = spec.image.family
        raise Error.new("Hot Dish has no cloud-init templates for the #{family} image family") unless FAMILIES.includes?(family)
        raise Error.new("#{spec.name} isn't a valid VM name") unless NAME_PATTERN.matches?(spec.name)
        raise Error.new("#{spec.username} isn't a valid username") unless USERNAME_PATTERN.matches?(spec.username)
        raise Error.new("#{spec.image.guest_agent_package} isn't a valid guest agent package name") unless PACKAGE_PATTERN.matches?(spec.image.guest_agent_package)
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
