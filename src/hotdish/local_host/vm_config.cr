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
          disks: disks(document)
        )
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

    def vm_config(name : String) : HostTypes::VmConfig
      inactive = Virsh.run!(["dumpxml", "--inactive", name], timeout: Virsh::QUICK).stdout
      live = domain_up?(name) ? Virsh.run!(["dumpxml", name], timeout: Virsh::QUICK).stdout : nil
      info = domain(name) || raise NotFound.new("no domain named #{name}")
      HostTypes::VmConfig.new(
        saved: VmConfigXml.read(inactive),
        running: live.try { |text| VmConfigXml.read(text) },
        autostart: info.autostart,
        kvm: VmConfigXml.kvm?(inactive)
      )
    end

    def change_vm_config(name : String, change : HostTypes::VmConfigChange) : HostTypes::VmConfig
      inactive = Virsh.run!(["dumpxml", "--inactive", name], timeout: Virsh::QUICK).stdout
      updated = inactive
      change.cpu_mode.try { |mode| updated = VmConfigXml.with_cpu_mode(updated, mode) }
      change.watchdog.try { |on| updated = VmConfigXml.with_watchdog(updated, on) }
      change.return_memory.try { |on| updated = VmConfigXml.with_return_memory(updated, on) }
      Virsh.run!(["define", "/dev/stdin"], input: updated, timeout: Virsh::QUICK) unless updated == inactive
      change.autostart.try do |on|
        Virsh.run!(on ? ["autostart", name] : ["autostart", "--disable", name], timeout: Virsh::QUICK)
      end
      config = vm_config(name)
      if change.return_memory && !config.saved.return_memory
        raise Error.new("#{@name}'s libvirt dropped the setting to give freed memory back, so it's older than 6.9. Upgrade libvirt and QEMU on #{@name} to use it")
      end
      config
    end
  end
end
