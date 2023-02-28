require "xml"
require "./backups"

module Hotdish
  module Backups
    module DomainXml
      record Disk, device : String, target : String, source : String?

      record Interface, kind : String, source : String, filter_ip : String? = nil

      record Options,
        name : String,
        mac : String,
        disk_path : String,
        console_log : String,
        vcpus : Int32,
        ram_mb : Int64,
        interface : Interface,
        nvram_path : String? = nil

      DROPPED_ANYWHERE = {"alias", "backingStore", "seclabel"}

      def self.parse(xml : String) : XML::Node
        XML.parse(xml, XML::ParserOptions::NOBLANKS | XML::ParserOptions::NONET)
      end

      def self.disks(xml : String) : Array(Disk)
        document = parse(xml)
        nodes = document.xpath_nodes("/domain/devices/disk")
        nodes.map do |node|
          Disk.new(
            node["device"]? || "disk",
            node.xpath_node("target").try(&.["dev"]?) || "",
            node.xpath_node("source").try { |source| source["file"]? || source["dev"]? || source["name"]? }
          )
        end
      rescue ex : XML::Error
        raise Error.new("the domain XML isn't valid: #{ex.message}")
      end

      def self.primary_disk(xml : String, preferred_path : String? = nil) : Disk
        candidates = disks(xml).select { |disk| disk.device == "disk" && !disk.target.empty? }
        raise Error.new("domain has no disk to back up") if candidates.empty?
        preferred = preferred_path ? candidates.find { |disk| disk.source == preferred_path } : nil
        preferred || candidates.first
      end

      def self.rewrite(xml : String, options : Options) : String
        document = parse(xml)
        root = document.root || raise Error.new("the domain XML has no root element")
        raise Error.new("the domain XML starts with #{root.name}, not domain") unless root.name == "domain"
        state = State.new
        XML.build(indent: "  ") do |builder|
          copy(root, builder, "domain", options, state, root: true)
        end
      rescue ex : XML::Error
        raise Error.new("the domain XML isn't valid: #{ex.message}")
      end

      private class State
        property disk_done = false
        property interface_done = false
      end

      private def self.copy(node : XML::Node, builder : XML::Builder, path : String, options : Options, state : State, root : Bool = false) : Nil
        attributes = {} of String => String
        node.attributes.each do |attribute|
          attributes[attribute.name] = attribute.content
        end
        attributes.delete("id") if root
        elements = node.children.select(&.element?)

        case path
        when "domain/name"
          return leaf(builder, "name", attributes, options.name)
        when "domain/memory", "domain/currentMemory"
          attributes["unit"] = "MiB"
          return leaf(builder, node.name, attributes, options.ram_mb.to_s)
        when "domain/vcpu"
          attributes.delete("current")
          return leaf(builder, "vcpu", attributes, options.vcpus.to_s)
        when "domain/os/nvram"
          nvram = options.nvram_path
          return unless nvram
          return leaf(builder, "nvram", attributes, nvram)
        when "domain/devices/disk"
          return copy_disk(node, builder, attributes, options, state)
        when "domain/devices/interface"
          return copy_interface(node, builder, options, state)
        when "domain/devices/serial/log", "domain/devices/console/log"
          attributes["file"] = options.console_log
        when "domain/devices/graphics"
          attributes.delete("port")
          attributes.delete("tlsPort")
          attributes["autoport"] = "yes"
        end

        if elements.empty?
          leaf(builder, node.name, attributes, node.content.strip)
        else
          builder.element(node.name, attributes) do
            elements.each do |child|
              next if skip?(child, path)
              copy(child, builder, "#{path}/#{child.name}", options, state)
            end
          end
        end
      end

      private def self.skip?(child : XML::Node, parent_path : String) : Bool
        return true if child.namespace
        return true if DROPPED_ANYWHERE.includes?(child.name)
        case "#{parent_path}/#{child.name}"
        when "domain/uuid", "domain/metadata", "domain/title"
          true
        when "domain/devices/serial/source", "domain/devices/console/source"
          true
        when "domain/devices/channel/source"
          true
        else
          false
        end
      end

      private def self.leaf(builder : XML::Builder, name : String, attributes : Hash(String, String), text : String) : Nil
        builder.element(name, attributes) do
          builder.text(text) unless text.empty?
        end
      end

      private def self.copy_disk(node : XML::Node, builder : XML::Builder, attributes : Hash(String, String), options : Options, state : State) : Nil
        return unless (attributes["device"]? || "disk") == "disk"
        return if state.disk_done
        state.disk_done = true
        raise Error.new("only disks stored as files can be restored") unless (attributes["type"]? || "file") == "file"
        builder.element("disk", attributes) do
          node.children.select(&.element?).each do |child|
            next if DROPPED_ANYWHERE.includes?(child.name) || child.namespace
            if child.name == "source"
              builder.element("source", {"file" => options.disk_path})
            else
              copy(child, builder, "domain/devices/disk/#{child.name}", options, state)
            end
          end
        end
      end

      private def self.copy_interface(node : XML::Node, builder : XML::Builder, options : Options, state : State) : Nil
        return if state.interface_done
        state.interface_done = true
        model = node.xpath_node("model").try(&.["type"]?) || "virtio"
        address = node.xpath_node("address")
        interface = options.interface
        builder.element("interface", {"type" => interface.kind}) do
          builder.element("mac", {"address" => options.mac})
          builder.element("source", {interface.kind => interface.source})
          builder.element("model", {"type" => model})
          if ip = interface.filter_ip
            builder.element("filterref", {"filter" => "clean-traffic"}) do
              builder.element("parameter", {"name" => "IP", "value" => ip})
            end
          end
          if address
            attributes = {} of String => String
            address.attributes.each { |attribute| attributes[attribute.name] = attribute.content }
            builder.element("address", attributes)
          end
        end
      end
    end
  end
end
