require "xml"
require "html"
require "../host"
require "./tuning"

module Hotdish
  class LocalHost < Host
    module ImportXml
      AGENT_CHANNEL = "org.qemu.guest_agent.0"
      SPICE_ONLY    = ["/domain/devices/channel[@type='spicevmc']", "/domain/devices/redirdev[@type='spicevmc']", "/domain/devices/audio[@type='spice']", "/domain/devices/smartcard"]

      def self.convert(xml : String, disks : Array(HostTypes::ImportDiskSpec), console_log : String, watchdog : Bool, return_memory : Bool = true) : String
        document = parse(xml)
        point_disks(document, disks)
        document.xpath_nodes("/domain/devices/disk/driver").each do |driver|
          next unless (driver.parent.try(&.[]?("device")) || "disk") == "disk"
          driver["discard"] = Tuning::DISCARD
          driver["detect_zeroes"] = Tuning::DISCARD
        end
        local_display(document)
        SPICE_ONLY.each { |path| document.xpath_nodes(path).each(&.unlink) }
        document.xpath_nodes("/domain/devices/serial | /domain/devices/console | /domain/devices/memballoon").each(&.unlink)
        devices = [
          %(<serial type="pty"><log file="#{HTML.escape(console_log)}" append="off"/></serial>),
          %(<console type="pty"><target type="serial" port="0"/></console>),
          Tuning.balloon_xml(return_memory),
        ]
        devices << %(<channel type="unix"><target type="virtio" name="#{AGENT_CHANNEL}"/></channel>) unless agent_channel?(document)
        devices << %(<watchdog model="i6300esb" action="reset"/>) if watchdog && document.xpath_node("/domain/devices/watchdog").nil?
        Tuning.upgrade(Tuning.with_devices(document.to_xml, devices))
      end

      def self.repoint(xml : String, disks : Array(HostTypes::ImportDiskSpec)) : String
        document = parse(xml)
        point_disks(document, disks)
        document.to_xml
      end

      def self.with_source(xml : String, target : String, path : String) : String
        repoint(xml, [HostTypes::ImportDiskSpec.new(target, path, 0_i64)])
      end

      def self.follow_disks(xml : String, current : String, folder : String) : String
        moved = parse(current).xpath_nodes("/domain/devices/disk").compact_map do |node|
          target = node.xpath_node("target").try(&.["dev"]?) || next
          path = node.xpath_node("source").try(&.["file"]?) || next
          HostTypes::ImportDiskSpec.new(target, path, 0_i64) if File.dirname(path) == folder
        end
        moved.empty? ? xml : repoint(xml, moved)
      end

      private def self.point_disks(document : XML::Node, disks : Array(HostTypes::ImportDiskSpec)) : Nil
        disks.each do |disk|
          node = document.xpath_node("/domain/devices/disk[target/@dev='#{disk.target}']") || raise Host::Error.new("the VM has no disk #{disk.target}")
          node["type"] = "file"
          source = node.xpath_node("source") || raise Host::Error.new("disk #{disk.target} has no source")
          source.attributes.map(&.name).each { |name| source.delete(name) }
          source["file"] = disk.path
          driver = node.xpath_node("driver") || raise Host::Error.new("disk #{disk.target} has no driver settings")
          driver["name"] = "qemu"
          driver["type"] = "qcow2"
        end
      end

      private def self.local_display(document : XML::Node) : Nil
        document.xpath_nodes("/domain/devices/graphics").each do |graphics|
          graphics.children.to_a.each(&.unlink)
          graphics.attributes.map(&.name).each { |name| graphics.delete(name) }
          graphics["type"] = "vnc"
          graphics["autoport"] = "yes"
          graphics["listen"] = "127.0.0.1"
        end
      end

      private def self.agent_channel?(document : XML::Node) : Bool
        document.xpath_nodes("/domain/devices/channel/target").any? { |target| target["name"]? == AGENT_CHANNEL }
      end

      private def self.parse(xml : String) : XML::Node
        document = XML.parse(xml, XML::ParserOptions::NONET | XML::ParserOptions::NOBLANKS)
        root = document.root
        raise Host::Error.new("the VM's definition isn't readable") unless root && root.name == "domain"
        document
      rescue error : XML::Error
        raise Host::Error.new("the VM's definition isn't readable: #{error.message}")
      end
    end
  end
end
