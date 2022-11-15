require "xml"
require "../../host"

module Hotdish
  class LocalHost < Host
    module Parsers
      module DomainXml
        record Interface,
          type : String,
          mac : String,
          source_attribute : String,
          source_value : String,
          model : String?,
          filter : String?,
          filter_ips : Array(String)

        def self.interfaces(xml : String) : Array(Interface)
          document = XML.parse(xml)
          nodes = document.xpath_nodes("/domain/devices/interface")
          nodes.compact_map do |node|
            mac = node.xpath_node("mac").try { |mac_node| mac_node["address"]? }
            next unless mac
            source = node.xpath_node("source")
            attribute, value = source_pair(node["type"]? || "", source)
            filter = node.xpath_node("filterref")
            ips = filter ? filter.xpath_nodes("parameter").select { |parameter| parameter["name"]? == "IP" }.compact_map { |parameter| parameter["value"]? } : [] of String
            Interface.new(
              type: node["type"]? || "bridge",
              mac: mac.downcase,
              source_attribute: attribute,
              source_value: value,
              model: node.xpath_node("model").try { |model_node| model_node["type"]? },
              filter: filter.try { |filter_node| filter_node["filter"]? },
              filter_ips: ips
            )
          end
        end

        def self.find_interface(xml : String, mac : String) : Interface?
          interfaces(xml).find { |interface| interface.mac == mac.downcase }
        end

        def self.filtered_interface_xml(interface : Interface, filter : String, address : String) : String
          XML.build(indent: "  ") do |builder|
            builder.element("interface", type: interface.type) do
              builder.element("mac", address: interface.mac)
              builder.element("source", {interface.source_attribute => interface.source_value}) unless interface.source_value.empty?
              builder.element("model", type: interface.model) if interface.model
              builder.element("filterref", filter: filter) do
                builder.element("parameter", name: "IP", value: address)
              end
            end
          end
        end

        def self.vnc_port(xml : String) : Int32?
          node = XML.parse(xml).xpath_node("/domain/devices/graphics[@type='vnc']")
          node.try { |graphics| graphics["port"]?.try(&.to_i?) }.try { |port| port > 0 ? port : nil }
        end

        private def self.source_pair(type : String, source : XML::Node?) : {String, String}
          return {"bridge", ""} unless source
          case type
          when "network" then {"network", source["network"]? || ""}
          when "direct"  then {"dev", source["dev"]? || ""}
          else                {"bridge", source["bridge"]? || ""}
          end
        end
      end
    end
  end
end
