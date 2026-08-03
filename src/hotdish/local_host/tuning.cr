require "xml"
require "../host"

module Hotdish
  class LocalHost < Host
    module Tuning
      DISCARD = "unmap"

      record Flags, discard : Bool

      def self.flags(xml : String) : Flags
        document = parse(xml)
        driver = primary_disk(document).try(&.xpath_node("driver"))
        Flags.new(discard: driver.try(&.[]?("discard")) == DISCARD)
      end

      def self.features(inactive : String, live : String?) : HostTypes::VmFeatures
        saved = flags(inactive)
        running = live ? flags(live) : nil
        pending = !running.nil? && saved.discard && !running.discard
        HostTypes::VmFeatures.new(discard: saved.discard, running: !live.nil?, pending_restart: pending)
      end

      def self.upgrade(xml : String) : String
        document = parse(xml)
        disk = primary_disk(document) || raise Host::Error.new("this VM has no disk to change")
        driver = disk.xpath_node("driver") || raise Host::Error.new("this VM's disk has no driver settings to change")
        driver["discard"] = DISCARD
        driver["detect_zeroes"] = DISCARD
        document.to_xml
      end

      def self.primary_disk(document : XML::Node) : XML::Node?
        document.xpath_nodes("/domain/devices/disk").find { |disk| (disk["device"]? || "disk") == "disk" }
      end

      private def self.parse(xml : String) : XML::Node
        document = XML.parse(xml, XML::ParserOptions::NONET)
        root = document.root
        raise Host::Error.new("the VM's definition isn't readable") unless root && root.name == "domain"
        document
      rescue error : XML::Error
        raise Host::Error.new("the VM's definition isn't readable: #{error.message}")
      end
    end

    def vm_features(name : String) : HostTypes::VmFeatures
      inactive = Virsh.run!(["dumpxml", "--inactive", name], timeout: Virsh::QUICK).stdout
      live = domain_up?(name) ? Virsh.run!(["dumpxml", name], timeout: Virsh::QUICK).stdout : nil
      Tuning.features(inactive, live)
    end

    def enable_vm_features(name : String) : HostTypes::VmFeatures
      inactive = Virsh.run!(["dumpxml", "--inactive", name], timeout: Virsh::QUICK).stdout
      unless Tuning.features(inactive, nil).complete?
        Virsh.run!(["define", "/dev/stdin"], input: Tuning.upgrade(inactive), timeout: Virsh::QUICK)
      end
      vm_features(name)
    end
  end
end
