require "xml"
require "./backups"
require "./domain_xml"

module Hotdish
  module Backups
    module BackupXml
      def self.build(disks : Array(DomainXml::Disk), primary : DomainXml::Disk, destination : String) : String
        XML.build(indent: "  ") do |xml|
          xml.element("domainbackup", {"mode" => "push"}) do
            xml.element("disks") do
              disks.each do |disk|
                next unless disk.device == "disk"
                if disk.target == primary.target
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
    end
  end
end
