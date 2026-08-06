require "xml"
require "../host"

module Hotdish
  class LocalHost < Host
    module Tuning
      DISCARD = "unmap"
      RNG     = "/dev/urandom"

      record Flags, discard : Bool, rng : Bool, cpu_weight : Bool

      def self.flags(xml : String) : Flags
        document = parse(xml)
        driver = primary_disk(document).try(&.xpath_node("driver"))
        rng = document.xpath_nodes("/domain/devices/rng").any? { |node| node["model"]? == "virtio" }
        shares = document.xpath_node("/domain/cputune/shares").try(&.content.strip.to_i?)
        Flags.new(discard: driver.try(&.[]?("discard")) == DISCARD, rng: rng, cpu_weight: !shares.nil?)
      end

      def self.features(inactive : String, live : String?) : HostTypes::VmFeatures
        saved = flags(inactive)
        running = live ? flags(live) : nil
        pending = !running.nil? && ((saved.discard && !running.discard) || (saved.rng && !running.rng))
        HostTypes::VmFeatures.new(discard: saved.discard, rng: saved.rng, cpu_weight: saved.cpu_weight, running: !live.nil?, pending_restart: pending)
      end

      def self.upgrade(xml : String) : String
        document = parse(xml)
        disk = primary_disk(document) || raise Host::Error.new("this VM has no disk to change")
        driver = disk.xpath_node("driver") || raise Host::Error.new("this VM's disk has no driver settings to change")
        driver["discard"] = DISCARD
        driver["detect_zeroes"] = DISCARD
        devices = [] of String
        devices << %(<rng model="virtio"><backend model="random">#{RNG}</backend></rng>) unless flags(xml).rng
        with_devices(document.to_xml, devices)
      end

      def self.with_devices(xml : String, devices : Array(String)) : String
        return xml if devices.empty?
        index = xml.rindex("</devices>") || raise Host::Error.new("this VM's definition has no devices section")
        result = xml.insert(index, devices.join("\n") + "\n")
        parse(result)
        result
      end

      def self.vcpus(xml : String) : Int32
        parse(xml).xpath_node("/domain/vcpu").try(&.content.strip.to_i?) || 1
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
      before = Tuning.features(inactive, nil)
      unless before.discard && before.rng
        Virsh.run!(["define", "/dev/stdin"], input: Tuning.upgrade(inactive), timeout: Virsh::QUICK)
      end
      set_cpu_weight(name, Tuning.vcpus(inactive)) unless before.cpu_weight
      vm_features(name)
    end

    def set_cpu_weight(name : String, vcpus : Int32) : Nil
      shares = "cpu_shares=#{HostTypes.cpu_shares(vcpus)}"
      Virsh.run!(["schedinfo", name, "--config", "--set", shares], timeout: Virsh::QUICK)
      Virsh.run!(["schedinfo", name, "--live", "--set", shares], timeout: Virsh::QUICK) if domain_up?(name)
    end
  end
end
