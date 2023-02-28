require "json"
require "./backups"

module Hotdish
  module Backups
    module Disk
      def self.free_bytes(path : String) : Int64
        result = Shell.run!("df", ["-Pk", path])
        line = result.stdout.lines.reject(&.strip.empty?).last? || raise Error.new("couldn't read free space for #{path}")
        fields = line.split
        (fields[3]?.try(&.to_i64?) || raise Error.new("couldn't read free space for #{path}")) * 1024
      end
    end

    module QemuImg
      record Info, format : String, virtual_size : Int64, actual_size : Int64?

      def self.info(path : String) : Info
        result = Shell.run!(Tools.qemu_img, ["info", "--output=json", path])
        json = JSON.parse(result.stdout)
        Info.new(json["format"].as_s, json["virtual-size"].as_i64, json["actual-size"]?.try(&.as_i64?))
      rescue ex : JSON::ParseException | KeyError | TypeCastError
        raise Error.new("couldn't read #{path} as a disk image: #{ex.message}")
      end

      def self.verify_qcow2(path : String, expected_virtual : Int64?) : Info
        info = self.info(path)
        raise Error.new("restored disk is #{info.format}, expected qcow2") unless info.format == "qcow2"
        if expected_virtual && info.virtual_size != expected_virtual
          raise Error.new("restored disk is #{info.virtual_size} bytes, backup recorded #{expected_virtual}")
        end
        info
      end
    end

    module Netplan
      def self.render(network : HostTypes::NetworkSpec) : String
        String.build do |io|
          io << "network:\n"
          io << "  version: 2\n"
          io << "  ethernets:\n"
          io << "    hotdish0:\n"
          io << "      match:\n"
          io << "        macaddress: \"#{network.mac}\"\n"
          io << "      dhcp4: false\n"
          io << "      dhcp6: false\n"
          io << "      addresses:\n"
          io << "        - \"#{network.address}/#{network.prefix}\"\n"
          io << "      routes:\n"
          io << "        - to: default\n"
          io << "          via: \"#{network.gateway}\"\n"
          unless network.dns.empty?
            io << "      nameservers:\n"
            io << "        addresses: [#{network.dns.map { |server| "\"#{server}\"" }.join(", ")}]\n"
          end
        end
      end
    end

    module Mac
      def self.random : String
        bytes = Random::Secure.random_bytes(3)
        "52:54:00:#{bytes.map { |byte| byte.to_s(16).rjust(2, '0') }.join(':')}"
      end
    end
  end
end
