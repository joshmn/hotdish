require "xml"
require "../host"
require "../rescue_state"

module Hotdish
  class LocalHost < Host
    module RescueXml
      OPTIONS = XML::ParserOptions::NOBLANKS | XML::ParserOptions::NONET

      def self.parse(xml : String) : XML::Node
        document = XML.parse(xml, OPTIONS)
        root = document.root || raise Host::Error.new("the domain definition is empty")
        raise Host::Error.new("the domain definition starts with #{root.name}, not domain") unless root.name == "domain"
        document
      rescue error : XML::Error
        raise Host::Error.new("the domain definition isn't valid xml: #{error.message}")
      end

      def self.build(xml : String, overlay : String, seed : String, nvram : String) : String
        document = parse(xml)
        root = document.root.not_nil!
        devices = root.xpath_node("devices") || raise Host::Error.new("the domain definition has no devices")
        os = root.xpath_node("os") || raise Host::Error.new("the domain definition has no os section")
        cdrom = devices.xpath_nodes("disk").find { |disk| disk["device"]? == "cdrom" }
        cdrom_target = cdrom.try(&.xpath_node("target"))
        target = cdrom_target.try(&.[]?("dev")) || "sda"
        bus = cdrom_target.try(&.[]?("bus")) || cdrom_bus(os)
        needs_scsi = bus == "scsi" && devices.xpath_nodes("controller").none? { |controller| controller["type"]? == "scsi" }
        devices.xpath_nodes("disk").each(&.unlink)
        devices.xpath_nodes(".//boot").each(&.unlink)
        efi = os["firmware"]? == "efi" || !os.xpath_node("loader").nil?
        nvram_node = os.xpath_node("nvram")
        nvram_node.content = nvram if efi && nvram_node
        has_boot = !os.xpath_node("boot").nil?
        {"on_reboot", "on_crash"}.each { |name| root.xpath_node(name).try { |node| node.content = "destroy" } }
        missing_lifecycle = {"on_reboot", "on_crash"}.select { |name| root.xpath_node(name).nil? }
        text = document.to_xml
        disks = XML.build_fragment do |builder|
          builder.element("disk", {"type" => "file", "device" => "disk"}) do
            builder.element("driver", {"name" => "qemu", "type" => "qcow2"})
            builder.element("source", {"file" => overlay})
            builder.element("target", {"dev" => "vda", "bus" => "virtio"})
          end
          builder.element("disk", {"type" => "file", "device" => "cdrom"}) do
            builder.element("driver", {"name" => "qemu", "type" => "raw"})
            builder.element("source", {"file" => seed})
            builder.element("target", {"dev" => target, "bus" => bus})
            builder.element("readonly")
          end
          builder.element("controller", {"type" => "scsi", "model" => "virtio-scsi"}) if needs_scsi
        end
        os_extra = XML.build_fragment do |builder|
          builder.element("nvram") { builder.text(nvram) } if efi && nvram_node.nil?
          builder.element("boot", {"dev" => "hd"}) unless has_boot
        end
        lifecycle = XML.build_fragment do |builder|
          missing_lifecycle.each { |name| builder.element(name) { builder.text("destroy") } }
        end
        text = inject_after(text, /<devices>/, disks.strip)
        text = inject_before(text, /<\/os>/, os_extra.strip) unless os_extra.strip.empty?
        text = inject_before(text, /<devices>/, lifecycle.strip) unless lifecycle.strip.empty?
        text
      end

      def self.cdrom_bus(os : XML::Node) : String
        type = os.xpath_node("type")
        arch = type.try(&.[]?("arch")) || ""
        machine = type.try(&.[]?("machine")) || ""
        return "scsi" if arch == "aarch64" || arch.starts_with?("arm")
        return "ide" if machine.starts_with?("pc-i440fx") || machine == "pc"
        "sata"
      end

      def self.disk_device(xml : String, target : String, preferred : String?) : String
        document = parse(xml)
        disks = document.xpath_nodes("/domain/devices/disk").select { |disk| (disk["device"]? || "disk") == "disk" }
        node = disks.find { |disk| source(disk) == preferred } || disks.first? || raise Host::Error.new("the saved definition has no disk to attach")
        node.xpath_nodes("address|boot|alias").each(&.unlink)
        target_node = node.xpath_node("target") || raise Host::Error.new("the saved disk has no target")
        target_node["dev"] = target
        target_node["bus"] = "virtio"
        node.to_xml
      end

      def self.primary_source(xml : String, preferred : String?) : String?
        document = parse(xml)
        disks = document.xpath_nodes("/domain/devices/disk").select { |disk| (disk["device"]? || "disk") == "disk" }
        node = disks.find { |disk| source(disk) == preferred } || disks.first?
        node.try { |disk| source(disk) }
      end

      def self.rescue?(xml : String) : Bool
        root = File.expand_path(Paths.rescues)
        parse(xml).xpath_nodes("/domain/devices/disk").any? do |disk|
          source(disk).try { |path| File.expand_path(path).starts_with?("#{root}/") } || false
        end
      end

      def self.source(disk : XML::Node) : String?
        disk.xpath_node("source").try { |node| node["file"]? || node["dev"]? }
      end

      private def self.inject_after(text : String, pattern : Regex, fragment : String) : String
        match = pattern.match(text) || raise Host::Error.new("couldn't find where to put the rescue disks")
        offset = match.end
        text[0, offset] + fragment + text[offset..]
      end

      private def self.inject_before(text : String, pattern : Regex, fragment : String) : String
        match = pattern.match(text) || raise Host::Error.new("couldn't find where to put the rescue settings")
        offset = match.begin
        text[0, offset] + fragment + text[offset..]
      end
    end
  end
end
