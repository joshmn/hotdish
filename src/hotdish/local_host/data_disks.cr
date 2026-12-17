require "./remove_data_disk"
require "./grow_data_disk"
require "./data_disk_checks"
require "./add_data_disk"
require "xml"
require "../host"
require "../paths"
require "../shell"
require "../data_disk_names"
require "../rescue_state"
require "./virsh"
require "./parsers"
require "./disk_inventory"

module Hotdish
  class LocalHost < Host
    DATA_DISK_TARGETS = DiskInventory::DATA_DISK_TARGETS
    DATA_DISK_MAX_GB  = 65536_i64

    property data_disk_detach_wait : Time::Span = 15.seconds

    def add_data_disk(name : String, disk : HostTypes::DataDisk) : HostTypes::DiskAttach
      AddDataDisk.new(self).add_data_disk(name, disk)
    end

    def grow_data_disk(name : String, disk : HostTypes::DataDisk) : Bool
      GrowDataDisk.new(self).grow_data_disk(name, disk)
    end

    def remove_data_disk(name : String, disk : HostTypes::DataDisk) : Nil
      RemoveDataDisk.new(self).remove_data_disk(name, disk)
    end

    def data_disks_ready? : Bool
      true
    end

    def self.data_disk_xml(path : String, target : String, serial : String) : String
      XML.build_fragment(indent: "  ") do |xml|
        xml.element("disk", {"type" => "file", "device" => "disk"}) do
          xml.element("driver", {"name" => "qemu", "type" => "qcow2", "discard" => "unmap"})
          xml.element("source", {"file" => path})
          xml.element("target", {"dev" => target, "bus" => "virtio"})
          xml.element("serial") { xml.text(serial) }
        end
      end
    end
  end
end
