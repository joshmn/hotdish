require "./rescue_mode"
require "./rescue_disk"
require "./rescue_boot"
require "ecr"
require "socket"
require "file_utils"
require "../host"
require "../paths"
require "../shell"
require "../runtime"
require "../rescue_state"
require "../jobs/reporter"
require "./virsh"
require "./parsers"
require "./cloud_init"
require "./rescue_xml"

module Hotdish
  class LocalHost < Host
    RESCUE_DISK_SIZE    = "10G"
    RESCUE_TARGET       = "vdb"
    RESCUE_MARKER       = "hotdish-rescue-ready-"
    RESCUE_SHUTDOWN     = 2.minutes
    RESCUE_CONSOLE_TAIL = 65536

    property rescue_wait_override : Time::Span? = nil
    property rescue_shutdown_wait : Time::Span = RESCUE_SHUTDOWN

    module RescueSeed
      PASSWORD_PATTERN = /\A[A-Za-z0-9-]{8,64}\z/

      class UserData
        include CloudInit::Quoting

        getter hostname : String
        getter username : String
        getter password : String
        getter ssh_keys : Array(String)
        getter motd : String
        getter marker : String

        def initialize(@hostname : String, @username : String, @password : String, @ssh_keys : Array(String), @motd : String, @marker : String)
        end

        ECR.def_to_s "#{__DIR__}/../../templates/ubuntu/rescue-user-data.ecr"
      end

      def self.hostname(name : String) : String
        "#{name[0, 56].rstrip('-')}-rescue"
      end

      def self.render(name : String, spec : HostTypes::RescueSpec, nonce : String) : CloudInit::Rendered
        raise Host::Error.new("#{name} isn't a valid VM name") unless CloudInit::NAME_PATTERN.matches?(name)
        raise Host::Error.new("#{spec.username} isn't a valid username") unless CloudInit::USERNAME_PATTERN.matches?(spec.username)
        raise Host::Error.new("the rescue password has to be 8 to 64 letters, numbers or dashes") unless PASSWORD_PATTERN.matches?(spec.password)
        raise Host::Error.new("the rescue marker isn't valid") unless nonce.matches?(/\A[a-f0-9]{6,32}\z/)
        host = hostname(name)
        keys = spec.ssh_keys.map(&.strip).reject(&.empty?).uniq
        user_data = UserData.new(host, spec.username, spec.password, keys, motd(name), "#{RESCUE_MARKER}#{nonce}").to_s
        meta_data = CloudInit::MetaData.new(host, "hotdish-rescue-#{name}-#{nonce}").to_s
        network = spec.network.try { |found| network_config(found) } || ""
        {user_data: user_data, meta_data: meta_data, network_config: network}
      end

      def self.motd(name : String) : String
        <<-TEXT
          Hot Dish rescue system for #{name}.

          #{name}'s own disk is /dev/vdb here. Check it with: lsblk -f /dev/vdb
          The Rescue mode section on #{name}'s page in Hot Dish has the
          mount steps for the system it runs.
          When you're done, run: sudo umount -R /mnt
          Then press Leave rescue in Hot Dish to boot #{name} from its own disk again.

          TEXT
      end

      private def self.network_config(network : HostTypes::NetworkSpec) : String
        raise Host::Error.new("#{network.mac} isn't a valid MAC address") unless network.mac.matches?(/\A(?:[0-9a-f]{2}:){5}[0-9a-f]{2}\z/i)
        raise Host::Error.new("#{network.address} isn't a valid address") unless Socket::IPAddress.valid?(network.address)
        raise Host::Error.new("#{network.gateway} isn't a valid gateway address") unless Socket::IPAddress.valid?(network.gateway)
        network.dns.each { |server| raise Host::Error.new("#{server} isn't a valid dns server address") unless Socket::IPAddress.valid?(server) }
        limit = Socket::IPAddress.new(network.address, 0).family.inet6? ? 128 : 32
        raise Host::Error.new("#{network.prefix} isn't a valid prefix length for #{network.address}") unless (1..limit).includes?(network.prefix)
        CloudInit::NetworkConfig.new(network.mac.downcase, network.address, network.prefix, network.gateway, network.dns, network.on_link).to_s
      end
    end

    def rescue_enter(name : String, spec : HostTypes::RescueSpec, reporter : Jobs::Reporter) : String
      RescueMode.new(self).rescue_enter(name, spec, reporter)
    end

    def rescue_boot(name : String, spec : HostTypes::RescueSpec, reporter : Jobs::Reporter) : Nil
      RescueMode.new(self).rescue_boot(name, spec, reporter)
    end

    def rescue_leave(name : String, domain_xml : String?, start : Bool, reporter : Jobs::Reporter) : Nil
      RescueMode.new(self).rescue_leave(name, domain_xml, start, reporter)
    end
  end
end
