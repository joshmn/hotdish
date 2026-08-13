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
            ips = filter ? filter.xpath_nodes("parameter").select { |parameter| {"IP", "IPV6"}.includes?(parameter["name"]?) }.compact_map { |parameter| parameter["value"]? } : [] of String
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

        def self.with_filter(xml : String, mac : String, filter : String, addresses : Array(String)) : String?
          document = XML.parse(xml)
          node = document.xpath_nodes("/domain/devices/interface").find do |candidate|
            candidate.xpath_node("mac").try { |mac_node| mac_node["address"]? }.try(&.downcase) == mac.downcase
          end
          return unless node
          node.xpath_nodes("filterref").each(&.unlink)
          snippet = XML.build_fragment do |builder|
            builder.element("filterref", filter: filter) do
              addresses.each { |address| builder.element("parameter", name: address.includes?(%(:)) ? "IPV6" : "IP", value: address) }
            end
          end
          node.to_xml(indent: 0).strip.sub(/<\/interface>\s*\z/, "#{snippet.strip}</interface>")
        end

        record Counts, maximum : Int64, current : Int64

        def self.vcpus(xml : String) : Counts?
          node = XML.parse(xml).xpath_node("/domain/vcpu") || return
          maximum = node.content.strip.to_i64? || return
          Counts.new(maximum, node["current"]?.try(&.to_i64?) || maximum)
        end

        def self.memory_kb(xml : String) : Counts?
          document = XML.parse(xml)
          maximum = document.xpath_node("/domain/memory").try { |node| to_kib(node.content, node["unit"]?) } || return
          current = document.xpath_node("/domain/currentMemory").try { |node| to_kib(node.content, node["unit"]?) } || maximum
          Counts.new(maximum, current)
        end

        private def self.to_kib(text : String, unit : String?) : Int64?
          value = text.strip.to_i64? || return
          case unit
          when nil, "KiB", "k" then value
          when "b", "bytes"    then value // 1024
          when "KB"            then value * 1000 // 1024
          when "M", "MiB"      then value * 1024
          when "MB"            then value * 1_000_000 // 1024
          when "G", "GiB"      then value * 1024 * 1024
          when "GB"            then value * 1_000_000_000 // 1024
          when "T", "TiB"      then value * 1024 * 1024 * 1024
          else                      value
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
