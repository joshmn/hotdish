require "xml"
require "../host"

module Hotdish
  class LocalHost < Host
    module Tuning
      DISCARD             = "unmap"
      RNG                 = "/dev/urandom"
      FREE_PAGE_REPORTING = "freePageReporting"

      record Flags, discard : Bool, rng : Bool, cpu_weight : Bool, panic : Bool, restarts_on_crash : Bool do
        def crash_recovery? : Bool
          panic && restarts_on_crash
        end
      end

      def self.flags(xml : String) : Flags
        document = parse(xml)
        driver = primary_disk(document).try(&.xpath_node("driver"))
        rng = document.xpath_nodes("/domain/devices/rng").any? { |node| node["model"]? == "virtio" }
        shares = document.xpath_node("/domain/cputune/shares").try(&.content.strip.to_i?)
        panic = !document.xpath_node("/domain/devices/panic").nil?
        restarts = document.xpath_node("/domain/on_crash").try(&.content.strip) == "restart"
        Flags.new(discard: driver.try(&.[]?("discard")) == DISCARD, rng: rng, cpu_weight: !shares.nil?, panic: panic, restarts_on_crash: restarts)
      end

      def self.features(inactive : String, live : String?) : HostTypes::VmFeatures
        saved = flags(inactive)
        running = live ? flags(live) : nil
        pending = !running.nil? && ((saved.discard && !running.discard) || (saved.rng && !running.rng) || (saved.crash_recovery? && !running.crash_recovery?))
        HostTypes::VmFeatures.new(discard: saved.discard, rng: saved.rng, cpu_weight: saved.cpu_weight, crash_recovery: saved.crash_recovery?, running: !live.nil?, pending_restart: pending)
      end

      def self.upgrade(xml : String) : String
        document = parse(xml)
        disk = primary_disk(document) || raise Host::Error.new("this VM has no disk to change")
        driver = disk.xpath_node("driver") || raise Host::Error.new("this VM's disk has no driver settings to change")
        driver["discard"] = DISCARD
        driver["detect_zeroes"] = DISCARD
        before = flags(xml)
        if crash = document.xpath_node("/domain/on_crash")
          crash.content = "restart"
        end
        devices = [] of String
        devices << %(<rng model="virtio"><backend model="random">#{RNG}</backend></rng>) unless before.rng
        devices << %(<panic model="#{VirtInstall.panic_model(arch(document))}"/>) unless before.panic
        text = with_devices(document.to_xml, devices)
        return text if document.xpath_node("/domain/on_crash")
        index = text.index("<devices>") || raise Host::Error.new("this VM's definition has no devices section")
        text.insert(index, "<on_crash>restart</on_crash>\n  ")
      end

      def self.balloon(document : XML::Node) : XML::Node?
        document.xpath_nodes("/domain/devices/memballoon").find { |node| node["model"]? == "virtio" }
      end

      def self.return_memory?(document : XML::Node) : Bool
        balloon(document).try(&.[]?(FREE_PAGE_REPORTING)) == "on"
      end

      def self.balloon_xml(return_memory : Bool) : String
        %(<memballoon model="virtio"#{return_memory ? %( #{FREE_PAGE_REPORTING}="on") : ""}><stats period="5"/></memballoon>)
      end

      def self.arch(document : XML::Node) : String
        document.xpath_node("/domain/os/type").try(&.[]?("arch")) || "x86_64"
      end

      def self.with_devices(xml : String, devices : Array(String)) : String
        return xml if devices.empty?
        index = xml.rindex("</devices>") || raise Host::Error.new("this VM's definition has no devices section")
        result = xml.insert(index, devices.join("\n") + "\n")
        parse(result)
        result
      end

      def self.shaping(mbit : Int32, burst_mb : Int32) : String
        average = HostTypes::VmLimits.kib_per_second(mbit)
        return "0" if average == 0
        burst = HostTypes::VmLimits.kib(burst_mb)
        burst > 0 ? "#{average},0,#{burst}" : average.to_s
      end

      def self.vcpus(xml : String) : Int32
        node = parse(xml).xpath_node("/domain/vcpu") || return 1
        node["current"]?.try(&.to_i?) || node.content.strip.to_i? || 1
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
  end
end
