require "xml"
require "../host"
require "./tuning"
require "./virt_install"

module Hotdish
  class LocalHost < Host
    module VmConfigXml
      WATCHDOG_MODEL  = "i6300esb"
      WATCHDOG_ACTION = "reset"
      KEEP_CPU_PARTS  = {"topology", "numa", "cache"}

      def self.read(xml : String) : HostTypes::VmSetup
        document = parse(xml)
        flags = Tuning.flags(xml)
        cpu = document.xpath_node("/domain/cpu")
        HostTypes::VmSetup.new(
          vcpus: vcpus(document),
          ram_mb: ram_mb(document),
          cpu_mode: cpu.try(&.[]?("mode")) || "default",
          cpu_model: cpu.try(&.xpath_node("model")).try(&.content.strip.presence),
          watchdog: document.xpath_nodes("/domain/devices/watchdog").any?,
          rng: flags.rng,
          discard: flags.discard,
          crash_recovery: flags.crash_recovery?,
          return_memory: Tuning.return_memory?(document),
          disks: disks(document),
          placement: placement(document)
        )
      end

      def self.placement(document : XML::Node) : HostTypes::CpuPlacement
        vcpu = document.xpath_node("/domain/vcpu")
        pins = document.xpath_nodes("/domain/cputune/vcpupin").compact_map do |pin|
          index = pin["vcpu"]?.try(&.to_i?) || next
          cpus = pin["cpuset"]?.try(&.strip.presence) || next
          HostTypes::VcpuPin.new(index, cpus)
        end
        memory = document.xpath_node("/domain/numatune/memory")
        HostTypes::CpuPlacement.new(
          cpuset: vcpu.try(&.[]?("cpuset")).try(&.strip.presence),
          vcpu_pins: pins.sort_by(&.vcpu),
          emulator_pin: document.xpath_node("/domain/cputune/emulatorpin").try(&.[]?("cpuset")).try(&.strip.presence),
          memory_mode: memory.try { |node| node["mode"]? || "strict" },
          memory_nodes: memory.try(&.[]?("nodeset")).try(&.strip.presence),
          automatic: vcpu.try(&.[]?("placement")) == "auto" || memory.try(&.[]?("placement")) == "auto"
        )
      end

      def self.with_numa(xml : String, pin : HostTypes::NumaPin, nodes : Array(HostTypes::NumaNode)) : String
        node = pin.node.try { |id| nodes.find(&.id.==(id)) || raise Host::Error.new("this host has no NUMA node #{id}") }
        document = parse(xml)
        vcpu = document.xpath_node("/domain/vcpu") || raise Host::Error.new("the VM's definition has no vcpu count to pin")
        vcpu["placement"] = "static"
        if node
          vcpu["cpuset"] = node.cpus
        else
          vcpu.delete("cpuset")
        end
        tune = kept_children(document.xpath_node("/domain/cputune"), {"vcpupin", "emulatorpin"})
        numa = kept_children(document.xpath_node("/domain/numatune"), {"memory"})
        document.xpath_node("/domain/cputune").try(&.unlink)
        document.xpath_node("/domain/numatune").try(&.unlink)
        if node
          tune << %(<emulatorpin cpuset="#{node.cpus}"/>)
          numa.unshift(%(<memory mode="#{pin.strict ? "strict" : "preferred"}" nodeset="#{node.id}"/>))
        end
        blocks = [] of String
        blocks << "<cputune>#{tune.join}</cputune>" unless tune.empty?
        blocks << "<numatune>#{numa.join}</numatune>" unless numa.empty?
        text = document.to_xml
        return checked(text) if blocks.empty?
        index = {"<cpu", "<clock", "<on_poweroff", "<devices"}.compact_map { |anchor| text.index(anchor) }.min? || raise Host::Error.new("the VM's definition has nowhere to put the CPU placement")
        checked(text.insert(index, blocks.join("\n  ") + "\n  "))
      end

      private def self.kept_children(parent : XML::Node?, dropped : Tuple) : Array(String)
        return [] of String unless parent
        parent.children.select { |child| child.element? && !dropped.includes?(child.name) }.map(&.to_xml)
      end

      def self.kvm?(xml : String) : Bool
        parse(xml).root.try(&.[]?("type")) == "kvm"
      end

      def self.with_cpu_mode(xml : String, mode : String) : String
        raise Host::Error.new("the cpu mode has to be #{VirtInstall::CPU_MODES.join(" or ")}") unless VirtInstall::CPU_MODES.includes?(mode)
        document = parse(xml)
        raise Host::Error.new("the cpu mode can only be changed on a host with KVM") unless document.root.try(&.[]?("type")) == "kvm"
        attributes = mode == "host-passthrough" ? {"mode" => "host-passthrough", "check" => "none", "migratable" => "on"} : {"mode" => "host-model", "check" => "partial"}
        cpu = document.xpath_node("/domain/cpu")
        unless cpu
          tag = "<cpu #{attributes.map { |key, value| %(#{key}="#{value}") }.join(" ")}/>"
          text = document.to_xml
          index = {"<clock", "<on_poweroff", "<devices"}.compact_map { |anchor| text.index(anchor) }.min? || raise Host::Error.new("the VM's definition has nowhere to put the cpu settings")
          return checked(text.insert(index, "#{tag}\n  "))
        end
        cpu.attributes.map(&.name).each { |name| cpu.delete(name) }
        attributes.each { |key, value| cpu[key] = value }
        cpu.children.select { |child| !(child.element? && KEEP_CPU_PARTS.includes?(child.name)) }.each(&.unlink)
        checked(document.to_xml)
      end

      def self.with_watchdog(xml : String, on : Bool) : String
        document = parse(xml)
        raise Host::Error.new("the VM's definition has no devices section") unless document.xpath_node("/domain/devices")
        existing = document.xpath_nodes("/domain/devices/watchdog")
        if on
          return xml unless existing.empty?
          Tuning.with_devices(document.to_xml, [%(<watchdog model="#{WATCHDOG_MODEL}" action="#{WATCHDOG_ACTION}"/>)])
        else
          return xml if existing.empty?
          existing.each(&.unlink)
          checked(document.to_xml)
        end
      end

      def self.with_return_memory(xml : String, on : Bool) : String
        document = parse(xml)
        raise Host::Error.new("the VM's definition has no devices section") unless document.xpath_node("/domain/devices")
        balloon = Tuning.balloon(document)
        unless balloon
          return xml unless on
          return Tuning.with_devices(document.to_xml, [Tuning.balloon_xml(true)])
        end
        return xml if Tuning.return_memory?(document) == on
        if on
          balloon[Tuning::FREE_PAGE_REPORTING] = "on"
        else
          balloon.delete(Tuning::FREE_PAGE_REPORTING)
        end
        checked(document.to_xml)
      end

      private def self.vcpus(document : XML::Node) : Int32
        node = document.xpath_node("/domain/vcpu")
        return 1 unless node
        node["current"]?.try(&.to_i?) || node.content.strip.to_i? || 1
      end

      private def self.ram_mb(document : XML::Node) : Int64
        node = document.xpath_node("/domain/memory") || return 0_i64
        value = node.content.strip.to_i64? || return 0_i64
        bytes = case (node["unit"]? || "KiB").downcase
                when "b", "bytes" then value
                when "k", "kib"   then value * 1024
                when "kb"         then value * 1000
                when "m", "mib"   then value * 1024 * 1024
                when "mb"         then value * 1_000_000
                when "g", "gib"   then value * 1024 * 1024 * 1024
                when "gb"         then value * 1_000_000_000
                else                   value * 1024
                end
        bytes // (1024 * 1024)
      end

      private def self.disks(document : XML::Node) : Array(String)
        document.xpath_nodes("/domain/devices/disk").compact_map do |disk|
          next unless (disk["device"]? || "disk") == "disk"
          disk.xpath_node("target").try(&.[]?("dev"))
        end.sort
      end

      private def self.checked(text : String) : String
        parse(text)
        text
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
