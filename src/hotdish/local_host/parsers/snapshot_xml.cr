require "xml"
require "../../host"

module Hotdish
  class LocalHost < Host
    module Parsers
      module SnapshotXml
        record Entry,
          name : String,
          description : String,
          state : String,
          created_at : Int64,
          parent : String?,
          disks : Hash(String, String) do
          def target : String?
            disks.keys.first?
          end

          def overlay : String?
            disks.values.first?
          end
        end

        def self.names(text : String) : Array(String)
          text.lines.map(&.strip).reject(&.empty?)
        end

        def self.parse(xml : String) : Entry
          document = XML.parse(xml)
          root = document.xpath_node("/domainsnapshot") || raise Host::Error.new("libvirt returned a snapshot without a domainsnapshot element")
          name = root.xpath_node("name").try(&.content.strip) || raise Host::Error.new("libvirt returned a snapshot without a name")
          disks = {} of String => String
          root.xpath_nodes("disks/disk").each do |disk|
            next unless disk["snapshot"]? == "external"
            file = disk.xpath_node("source").try { |source| source["file"]? }
            disks[disk["name"]] = file if file
          end
          Entry.new(
            name: name,
            description: root.xpath_node("description").try(&.content.strip) || "",
            state: root.xpath_node("state").try(&.content.strip) || "unknown",
            created_at: root.xpath_node("creationTime").try(&.content.strip.to_i64?) || 0_i64,
            parent: root.xpath_node("parent/name").try(&.content.strip),
            disks: disks
          )
        rescue error : XML::Error
          raise Host::Error.new("couldn't read the snapshot description from libvirt: #{error.message}")
        end

        def self.domain_state(state : String) : String
          state == "disk-snapshot" ? "running" : state.tr("-", "_")
        end
      end

      module DiskXml
        def self.source(xml : String, target : String) : String?
          disk_node(XML.parse(xml), target).try { |disk| disk.xpath_node("source").try { |source| source["file"]? } }
        end

        def self.chain(xml : String, target : String) : Array(String)
          files = [] of String
          node = disk_node(XML.parse(xml), target)
          while node
            node.xpath_node("source").try(&.["file"]?).try { |file| files << file }
            node = node.xpath_node("backingStore")
          end
          files
        end

        def self.backing?(xml : String, target : String) : Bool
          !!disk_node(XML.parse(xml), target).try(&.xpath_node("backingStore"))
        end

        def self.with_source(xml : String, target : String, path : String) : String?
          document = XML.parse(xml)
          disk = disk_node(document, target) || return
          source = disk.xpath_node("source") || return
          source["file"] = path
          disk.xpath_nodes("backingStore").each(&.unlink)
          document.to_xml
        end

        private def self.disk_node(document : XML::Node, target : String) : XML::Node?
          document.xpath_nodes("/domain/devices/disk").find do |disk|
            disk["device"]? == "disk" && disk.xpath_node("target").try { |node| node["dev"]? } == target
          end
        end
      end

      module BlockJob
        PROGRESS = /\[\s*(\d+)(?:\.\d+)?\s*%\]/
        RAW_CUR  = /^\s*cur=(\d+)\s*$/m
        RAW_END  = /^\s*end=(\d+)\s*$/m

        def self.percent(text : String) : Int32?
          PROGRESS.match(text).try { |match| match[1].to_i }
        end

        def self.bytes(text : String) : {Int64, Int64}?
          done = RAW_CUR.match(text).try(&.[1].to_i64?)
          total = RAW_END.match(text).try(&.[1].to_i64?)
          done && total ? {done, total} : nil
        end

        def self.none?(text : String) : Bool
          text.includes?("No current block job")
        end
      end

      module ImageInfo
        def self.format(text : String) : String
          document = JSON.parse(text)
          (document.as_a? ? document.as_a.first : document)["format"].as_s
        rescue error : JSON::ParseException | KeyError | TypeCastError | IndexError
          raise Error.new("qemu-img info output isn't valid: #{error.message}")
        end
      end
    end
  end
end
