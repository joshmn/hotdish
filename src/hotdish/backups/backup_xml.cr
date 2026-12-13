require "xml"
require "./backups"
require "./domain_xml"

module Hotdish
  module Backups
    module BackupXml
      def self.build(disks : Array(DomainXml::Disk), primary : DomainXml::Disk, destination : String, incremental : String? = nil) : String
        build(disks, {primary.target => destination}, incremental)
      end

      def self.build(disks : Array(DomainXml::Disk), destinations : Hash(String, String), incremental : String? = nil) : String
        XML.build(indent: "  ") do |xml|
          xml.element("domainbackup", {"mode" => "push"}) do
            xml.element("incremental") { xml.text(incremental) } if incremental
            xml.element("disks") do
              disks.each do |disk|
                next unless disk.device == "disk"
                if destination = destinations[disk.target]?
                  xml.element("disk", {"name" => disk.target, "backup" => "yes", "type" => "file"}) do
                    xml.element("target", {"file" => destination})
                    xml.element("driver", {"type" => "qcow2"})
                  end
                else
                  xml.element("disk", {"name" => disk.target, "backup" => "no"})
                end
              end
            end
          end
        end
      end

      def self.pull(disks : Array(DomainXml::Disk), scratch : Hash(String, String), socket : String, incremental : String? = nil) : String
        XML.build(indent: "  ") do |xml|
          xml.element("domainbackup", {"mode" => "pull"}) do
            xml.element("incremental") { xml.text(incremental) } if incremental
            xml.element("server", {"transport" => "unix", "socket" => socket})
            xml.element("disks") do
              disks.each do |disk|
                next unless disk.device == "disk"
                if file = scratch[disk.target]?
                  xml.element("disk", {"name" => disk.target, "backup" => "yes", "type" => "file", "exportname" => disk.target}) do
                    xml.element("driver", {"type" => "qcow2"})
                    xml.element("scratch", {"file" => file})
                  end
                else
                  xml.element("disk", {"name" => disk.target, "backup" => "no"})
                end
              end
            end
          end
        end
      end

      def self.checkpoint(name : String, disks : Array(DomainXml::Disk), primary : DomainXml::Disk, extra_targets : Array(String) = [] of String) : String
        XML.build(indent: "  ") do |xml|
          xml.element("domaincheckpoint") do
            xml.element("name") { xml.text(name) }
            xml.element("description") { xml.text("Hot Dish backup") }
            xml.element("disks") do
              disks.each do |disk|
                next unless disk.device == "disk"
                xml.element("disk", {"name" => disk.target, "checkpoint" => disk.target == primary.target || extra_targets.includes?(disk.target) ? "bitmap" : "no"})
              end
            end
          end
        end
      end
    end
  end
end
