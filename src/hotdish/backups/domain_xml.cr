require "xml"
require "uri"
require "./backups"

module Hotdish
  module Backups
    module DomainXml
      record Disk, device : String, target : String, source : String?

      record Interface, kind : String, source : String, filter_ip : String? = nil

      record DataDisk, name : String, target : String, path : String

      record Options,
        name : String,
        mac : String,
        disk_path : String,
        console_log : String,
        vcpus : Int32,
        ram_mb : Int64,
        interface : Interface,
        nvram_path : String? = nil,
        uuid : String? = nil,
        domain_type : String? = nil,
        inbound : Bool = true,
        outbound : Bool = true,
        data_disks : Array(DataDisk) = [] of DataDisk

      DATA_DISK_NAME   = /\A[a-z][a-z0-9]{0,11}\z/
      DATA_DISK_TARGET = /\A(vd|sd)[a-z]{1,2}\z/

      def self.data_disks(xml : String, primary : Disk) : Array(DataDisk)
        document = parse(xml)
        found = [] of DataDisk
        document.xpath_nodes("/domain/devices/disk").each do |node|
          next unless (node["device"]? || "disk") == "disk"
          target = node.xpath_node("target").try(&.["dev"]?) || next
          next if target == primary.target
          source = node.xpath_node("source").try(&.["file"]?) || next
          serial = node.xpath_node("serial").try(&.content.strip)
          name = serial && serial.matches?(DATA_DISK_NAME) ? serial : target
          next unless name.matches?(DATA_DISK_NAME) && target.matches?(DATA_DISK_TARGET)
          next if found.any? { |disk| disk.name == name }
          found << DataDisk.new(name, target, source)
        end
        found
      rescue ex : XML::Error
        raise Error.new("the domain XML isn't valid: #{ex.message}")
      end

      TOKEN         = /\A[\w.\-:]+\z/
      DIGITS        = /\A\d{1,9}\z/
      FIRMWARE_DIR  = %r{\A/usr/share/[\w.\-/]+\z}
      AGENT_CHANNEL = "org.qemu.guest_agent.0"
      UUID          = /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/i

      def self.parse(xml : String) : XML::Node
        XML.parse(xml, XML::ParserOptions::NOBLANKS | XML::ParserOptions::NONET)
      end

      def self.disks(xml : String) : Array(Disk)
        document = parse(xml)
        nodes = document.xpath_nodes("/domain/devices/disk")
        nodes.map do |node|
          Disk.new(
            node["device"]? || "disk",
            node.xpath_node("target").try(&.["dev"]?) || "",
            node.xpath_node("source").try { |source| source["file"]? || source["dev"]? || source["name"]? }
          )
        end
      rescue ex : XML::Error
        raise Error.new("the domain XML isn't valid: #{ex.message}")
      end

      record Facts, vcpus : Int32?, memory_mb : Int64?, osinfo : String?

      MEMORY_UNITS = {"b" => 1_i64, "bytes" => 1_i64, "k" => 1024_i64, "kib" => 1024_i64, "kb" => 1000_i64, "m" => 1024_i64**2, "mib" => 1024_i64**2, "mb" => 1000_i64**2, "g" => 1024_i64**3, "gib" => 1024_i64**3, "gb" => 1000_i64**3}
      OSINFO_ID    = /\A[a-z][a-z0-9.\-]{0,40}\z/

      def self.facts(xml : String) : Facts
        document = parse(xml)
        vcpus = document.xpath_node("/domain/vcpu").try(&.content.strip.to_i?).try { |count| count > 0 ? count : nil }
        memory = document.xpath_node("/domain/memory").try do |node|
          amount = node.content.strip.to_i64? || next nil
          unit = MEMORY_UNITS[(node["unit"]? || "KiB").downcase]? || next nil
          amount * unit // (1024_i64 * 1024)
        end
        memory = nil if memory && memory <= 0
        osinfo = document.xpath_node("//*[local-name()='os'][@id]").try { |node| short_osinfo(node["id"]) }
        Facts.new(vcpus, memory, osinfo)
      rescue ex : XML::Error
        raise Error.new("the domain XML isn't valid: #{ex.message}")
      end

      def self.short_osinfo(id : String) : String?
        segments = URI.parse(id).path.split('/').reject(&.empty?)
        return nil unless segments.size >= 2
        short = "#{segments[-2]}#{segments[-1]}".downcase
        OSINFO_ID.matches?(short) ? short : nil
      rescue URI::Error
        nil
      end

      def self.layered?(xml : String, target : String) : Bool
        node = disk_node(xml, target) || return true
        !node.xpath_node("backingStore/source").nil?
      end

      def self.layers(xml : String, target : String) : Array(String)
        node = disk_node(xml, target) || return [] of String
        node.xpath_nodes("source | .//backingStore/source").compact_map { |source| source["file"]? || source["dev"]? }
      end

      def self.driver_type(xml : String, target : String) : String?
        disk_node(xml, target).try(&.xpath_node("driver")).try(&.["type"]?)
      end

      private def self.disk_node(xml : String, target : String) : XML::Node?
        parse(xml).xpath_nodes("/domain/devices/disk").find { |node| node.xpath_node("target").try(&.["dev"]?) == target }
      rescue ex : XML::Error
        raise Error.new("the domain XML isn't valid: #{ex.message}")
      end

      def self.primary_disk(xml : String, preferred_path : String? = nil) : Disk
        candidates = disks(xml).select { |disk| disk.device == "disk" && !disk.target.empty? }
        raise Error.new("the domain XML lists no disk to back up") if candidates.empty?
        preferred = preferred_path ? candidates.find { |disk| disk.source == preferred_path } : nil
        preferred || candidates.first
      end

      def self.rewrite(xml : String, options : Options) : String
        document = parse(xml)
        root = document.root || raise Error.new("the domain XML has no root element")
        raise Error.new("the domain XML starts with #{root.name}, not domain") unless root.name == "domain"
        XML.build(indent: "  ") do |builder|
          builder.element("domain", {"type" => choose(options.domain_type || root["type"]?, {"kvm", "qemu"}, "kvm")}) do
            text(builder, "name", options.name)
            options.uuid.try { |uuid| text(builder, "uuid", uuid.downcase) if uuid.matches?(UUID) }
            text(builder, "memory", options.ram_mb.to_s, {"unit" => "MiB"})
            text(builder, "currentMemory", options.ram_mb.to_s, {"unit" => "MiB"})
            text(builder, "vcpu", options.vcpus.to_s, {"placement" => "static"})
            write_cputune(root, builder, options)
            write_os(root, builder, options)
            write_features(root, builder)
            write_cpu(root, builder, options.vcpus)
            write_clock(root, builder)
            {"on_poweroff", "on_reboot", "on_crash"}.each do |name|
              value = root.xpath_node(name).try(&.content.strip)
              text(builder, name, value) if value && LIFECYCLE.includes?(value)
            end
            write_devices(root, builder, options)
          end
        end
      rescue ex : XML::Error
        raise Error.new("the domain XML isn't valid: #{ex.message}")
      end

      LIFECYCLE = {"destroy", "restart", "preserve", "rename-restart", "coredump-destroy", "coredump-restart"}

      private def self.choose(value : String?, allowed : Tuple, default : String) : String
        value && allowed.includes?(value) ? value : default
      end

      private def self.token(value : String?) : String?
        value if value && value.matches?(TOKEN)
      end

      private def self.digits(value : String?) : String?
        value if value && value.matches?(DIGITS)
      end

      private def self.pick(node : XML::Node?, names : Array(String)) : Hash(String, String)
        result = {} of String => String
        return result unless node
        names.each do |name|
          value = token(node[name]?)
          result[name] = value if value
        end
        result
      end

      private def self.limited(node : XML::Node?, name : String, allowed : Tuple) : Hash(String, String)
        result = {} of String => String
        value = node.try(&.[name]?)
        result[name] = value if value && allowed.includes?(value)
        result
      end

      private def self.text(builder : XML::Builder, name : String, content : String, attributes : Hash(String, String) = {} of String => String) : Nil
        builder.element(name, attributes) { builder.text(content) }
      end

      private def self.empty(builder : XML::Builder, name : String, attributes : Hash(String, String) = {} of String => String) : Nil
        builder.element(name, attributes)
      end

      private def self.firmware_path(value : String, what : String) : String
        raise Error.new("#{what} #{value.inspect} isn't a firmware file under /usr/share") unless value.matches?(FIRMWARE_DIR) && !value.includes?("..")
        value
      end

      private def self.write_os(root : XML::Node, builder : XML::Builder, options : Options) : Nil
        os = root.xpath_node("os") || raise Error.new("the domain XML has no os section")
        attributes = limited(os, "firmware", {"efi", "bios"})
        builder.element("os", attributes) do
          type = os.xpath_node("type")
          text(builder, "type", "hvm", pick(type, ["arch", "machine"]))
          if firmware = os.xpath_node("firmware")
            builder.element("firmware") do
              firmware.xpath_nodes("feature").each do |feature|
                name = feature["name"]?
                next unless name && {"enrolled-keys", "secure-boot"}.includes?(name)
                empty(builder, "feature", {"enabled" => choose(feature["enabled"]?, {"yes", "no"}, "no"), "name" => name})
              end
            end
          end
          if loader = os.xpath_node("loader")
            loader_attributes = {} of String => String
            loader_attributes.merge!(limited(loader, "readonly", {"yes", "no"}))
            loader_attributes.merge!(limited(loader, "type", {"pflash", "rom"}))
            loader_attributes.merge!(limited(loader, "secure", {"yes", "no"}))
            loader_attributes.merge!(limited(loader, "format", {"raw", "qcow2"}))
            path = loader.content.strip
            text(builder, "loader", path.empty? ? "" : firmware_path(path, "loader"), loader_attributes)
          end
          nvram = os.xpath_node("nvram")
          if nvram && (target = options.nvram_path)
            nvram_attributes = {} of String => String
            if template = nvram["template"]?
              nvram_attributes["template"] = firmware_path(template, "nvram template")
            end
            nvram_attributes.merge!(limited(nvram, "format", {"raw", "qcow2"}))
            text(builder, "nvram", target, nvram_attributes)
          end
          empty(builder, "boot", {"dev" => "hd"})
        end
      end

      private def self.write_cputune(root : XML::Node, builder : XML::Builder, options : Options) : Nil
        return unless root.xpath_node("cputune/shares")
        builder.element("cputune") { text(builder, "shares", HostTypes.cpu_shares(options.vcpus).to_s) }
      end

      private def self.write_features(root : XML::Node, builder : XML::Builder) : Nil
        features = root.xpath_node("features") || return
        builder.element("features") do
          features.children.select(&.element?).each do |feature|
            if feature.name == "hyperv"
              write_hyperv(feature, builder)
              next
            end
            next unless {"acpi", "apic", "pae", "vmport", "smm", "ioapic", "gic"}.includes?(feature.name)
            empty(builder, feature.name, pick(feature, ["state", "version", "driver"]))
          end
        end
      end

      HYPERV_FEATURES = {"relaxed", "vapic", "spinlocks", "vpindex", "runtime", "synic", "stimer", "reset", "frequencies", "reenlightenment", "tlbflush", "ipi", "avic", "evmcs"}

      private def self.write_hyperv(hyperv : XML::Node, builder : XML::Builder) : Nil
        builder.element("hyperv", limited(hyperv, "mode", {"custom", "passthrough"})) do
          hyperv.children.select(&.element?).each do |feature|
            next unless HYPERV_FEATURES.includes?(feature.name)
            attributes = limited(feature, "state", {"on", "off"})
            if retries = digits(feature["retries"]?)
              attributes["retries"] = retries
            end
            empty(builder, feature.name, attributes)
          end
        end
      end

      private def self.write_cpu(root : XML::Node, builder : XML::Builder, vcpus : Int32) : Nil
        cpu = root.xpath_node("cpu") || return
        attributes = {} of String => String
        attributes.merge!(limited(cpu, "mode", {"custom", "host-model", "host-passthrough", "maximum"}))
        attributes.merge!(limited(cpu, "match", {"exact", "minimum", "strict"}))
        attributes.merge!(limited(cpu, "check", {"none", "partial", "full"}))
        attributes.merge!(limited(cpu, "migratable", {"on", "off"}))
        builder.element("cpu", attributes) do
          if model = cpu.xpath_node("model")
            name = token(model.content.strip)
            text(builder, "model", name, limited(model, "fallback", {"allow", "forbid"})) if name
          end
          write_topology(cpu, builder, vcpus)
          cpu.xpath_nodes("feature").each do |feature|
            name = token(feature["name"]?)
            next unless name
            empty(builder, "feature", {"policy" => choose(feature["policy"]?, {"force", "require", "optional", "disable", "forbid"}, "require"), "name" => name})
          end
        end
      end

      private def self.write_topology(cpu : XML::Node, builder : XML::Builder, vcpus : Int32) : Nil
        topology = cpu.xpath_node("topology") || return
        attributes = {} of String => String
        total = 1_i64
        {"sockets", "dies", "clusters", "cores", "threads"}.each do |key|
          value = topology[key]?
          next if value.nil? && (key == "dies" || key == "clusters")
          count = digits(value).try(&.to_i) || return
          return if count.zero?
          total *= count
          return if total > vcpus
          attributes[key] = count.to_s
        end
        empty(builder, "topology", attributes) if total == vcpus
      end

      private def self.write_clock(root : XML::Node, builder : XML::Builder) : Nil
        clock = root.xpath_node("clock") || return
        builder.element("clock", limited(clock, "offset", {"utc", "localtime"})) do
          clock.xpath_nodes("timer").each do |timer|
            name = token(timer["name"]?)
            next unless name
            attributes = {"name" => name}
            attributes.merge!(limited(timer, "tickpolicy", {"delay", "catchup", "merge", "discard"}))
            attributes.merge!(limited(timer, "present", {"yes", "no"}))
            empty(builder, "timer", attributes)
          end
        end
      end

      X86_ARCHES        = {"x86_64", "i686"}
      USB_MODELS        = {"qemu-xhci", "nec-xhci", "ich9-ehci1", "piix3-uhci", "piix4-uhci", "none"}
      SERIAL_TARGETS    = {"isa-serial", "system-serial", "pci-serial", "usb-serial"}
      SERIAL_MODEL_ARCH = {"aarch64" => "pl011", "armv7l" => "pl011"}

      def self.arch(root : XML::Node) : String
        root.xpath_node("os/type").try(&.[]?("arch")).try { |value| token(value) } || "x86_64"
      end

      private def self.x86?(root : XML::Node) : Bool
        X86_ARCHES.includes?(arch(root))
      end

      private def self.usb_model(devices : XML::Node) : String?
        controller = devices.xpath_nodes("controller").find { |node| node["type"]? == "usb" && (node["index"]? || "0") == "0" } || return
        model = controller["model"]? || return
        USB_MODELS.includes?(model) ? model : nil
      end

      private def self.write_devices(root : XML::Node, builder : XML::Builder, options : Options) : Nil
        devices = root.xpath_node("devices") || raise Error.new("the domain XML has no devices section")
        x86 = x86?(root)
        usb = x86 ? nil : usb_model(devices)
        builder.element("devices") do
          write_disk(devices, builder, options)
          write_data_disks(builder, options)
          write_interface(devices, builder, options)
          empty(builder, "controller", {"type" => "usb", "index" => "0", "model" => usb}) if usb
          if serial = devices.xpath_node("serial")
            builder.element("serial", {"type" => "pty"}) do
              empty(builder, "log", {"file" => options.console_log, "append" => "off"})
              write_serial_target(serial, builder, x86 ? "isa-serial" : "system-serial", SERIAL_MODEL_ARCH[arch(root)]? || "isa-serial")
            end
          end
          if devices.xpath_node("console")
            builder.element("console", {"type" => "pty"}) do
              empty(builder, "target", {"type" => "serial", "port" => "0"})
            end
          end
          if devices.xpath_nodes("channel").any? { |channel| channel.xpath_node("target").try(&.["name"]?) == AGENT_CHANNEL }
            builder.element("channel", {"type" => "unix"}) do
              empty(builder, "target", {"type" => "virtio", "name" => AGENT_CHANNEL})
            end
          end
          devices.xpath_nodes("input").each do |input|
            type = input["type"]?
            bus = input["bus"]?
            next unless type && bus && {"tablet", "mouse", "keyboard"}.includes?(type) && {"usb", "ps2", "virtio"}.includes?(bus)
            next if bus == "usb" && !x86 && (usb.nil? || usb == "none")
            next if bus == "ps2" && !x86
            empty(builder, "input", {"type" => type, "bus" => bus})
          end
          if devices.xpath_node("graphics")
            builder.element("graphics", {"type" => "vnc", "autoport" => "yes", "listen" => "127.0.0.1"}) do
              empty(builder, "listen", {"type" => "address", "address" => "127.0.0.1"})
            end
          end
          if video = devices.xpath_node("video/model")
            attributes = limited(video, "type", {"virtio", "qxl", "vga", "cirrus", "bochs", "ramfb", "none"})
            {"vram", "ram", "vgamem", "heads"}.each do |key|
              value = digits(video[key]?)
              attributes[key] = value if value
            end
            builder.element("video") { empty(builder, "model", attributes) } if attributes.has_key?("type")
          end
          if (tpm = devices.xpath_node("tpm")) && tpm.xpath_node("backend").try(&.["type"]?) == "emulator"
            builder.element("tpm", limited(tpm, "model", {"tpm-crb", "tpm-tis", "tpm-tis-device"})) do
              backend = tpm.xpath_node("backend").not_nil!
              empty(builder, "backend", {"type" => "emulator"}.merge(limited(backend, "version", {"2.0", "1.2"})))
            end
          end
          if devices.xpath_node("rng")
            builder.element("rng", {"model" => "virtio"}) do
              text(builder, "backend", "/dev/urandom", {"model" => "random"})
            end
          end
          if watchdog = devices.xpath_node("watchdog")
            model = watchdog["model"]?
            if model && {"i6300esb", "itco", "ib700"}.includes?(model)
              empty(builder, "watchdog", {"model" => model, "action" => choose(watchdog["action"]?, {"reset", "shutdown", "poweroff", "pause", "none", "dump", "inject-nmi"}, "reset")})
            end
          end
          if panic = devices.xpath_node("panic")
            model = panic["model"]?
            empty(builder, "panic", {"model" => model}) if model && {"isa", "pvpanic"}.includes?(model)
          end
          if balloon = devices.xpath_node("memballoon")
            empty(builder, "memballoon", {"model" => choose(balloon["model"]?, {"virtio", "none"}, "virtio")})
          end
        end
      end

      private def self.write_serial_target(serial : XML::Node, builder : XML::Builder, default_type : String, default_model : String) : Nil
        target = serial.xpath_node("target")
        port = digits(target.try(&.["port"]?)) || "0"
        type = choose(target.try(&.["type"]?), SERIAL_TARGETS, default_type)
        type = default_type if type == "isa-serial" && default_type != "isa-serial"
        builder.element("target", {"type" => type, "port" => port}) do
          model = token(target.try(&.xpath_node("model")).try(&.["name"]?)) || default_model
          model = default_model if model == "isa-serial" && type != "isa-serial"
          empty(builder, "model", {"name" => model})
        end
      end

      private def self.write_disk(devices : XML::Node, builder : XML::Builder, options : Options) : Nil
        node = devices.xpath_nodes("disk").find { |disk| (disk["device"]? || "disk") == "disk" }
        raise Error.new("the domain XML has no disk to restore") unless node
        raise Error.new("only disks stored as files can be restored") unless (node["type"]? || "file") == "file"
        builder.element("disk", {"type" => "file", "device" => "disk"}) do
          driver = node.xpath_node("driver")
          attributes = {"name" => "qemu", "type" => "qcow2"}
          attributes.merge!(pick(driver, ["cache", "discard", "io", "detect_zeroes"]))
          empty(builder, "driver", attributes)
          empty(builder, "source", {"file" => options.disk_path})
          target = node.xpath_node("target")
          empty(builder, "target", {"dev" => token(target.try(&.["dev"]?)) || "vda", "bus" => choose(target.try(&.["bus"]?), {"virtio", "scsi", "sata", "ide"}, "virtio")})
          write_iotune(node, builder)
        end
      end

      IOTUNE = {"read_bytes_sec", "write_bytes_sec", "read_iops_sec", "write_iops_sec"}

      private def self.write_iotune(disk : XML::Node, builder : XML::Builder) : Nil
        iotune = disk.xpath_node("iotune") || return
        values = IOTUNE.compact_map do |name|
          value = digits(iotune.xpath_node(name).try(&.content.strip))
          value && value != "0" ? {name, value} : nil
        end
        return if values.empty?
        builder.element("iotune") { values.each { |(name, value)| text(builder, name, value) } }
      end

      def self.bandwidth_directions(xml : String) : Array(String)
        parse(xml).xpath_nodes("/domain/devices/interface[1]/bandwidth/*").compact_map do |node|
          {"inbound", "outbound"}.includes?(node.name) && node["average"]?.try(&.to_i64?).try(&.> 0) ? node.name : nil
        end
      rescue ex : XML::Error
        raise Error.new("the domain XML isn't valid: #{ex.message}")
      end

      def self.dropped_bandwidth(xml : String, options : Options) : Array(String)
        bandwidth_directions(xml).reject { |direction| direction == "inbound" ? options.inbound : options.outbound }
      end

      private def self.write_bandwidth(interface : XML::Node?, builder : XML::Builder, options : Options) : Nil
        bandwidth = interface.try(&.xpath_node("bandwidth")) || return
        directions = {"inbound", "outbound"}.compact_map do |direction|
          next if direction == "inbound" ? !options.inbound : !options.outbound
          node = bandwidth.xpath_node(direction) || next
          attributes = {} of String => String
          {"average", "peak", "burst"}.each do |key|
            value = digits(node[key]?)
            attributes[key] = value if value
          end
          attributes.has_key?("average") ? {direction, attributes} : nil
        end
        return if directions.empty?
        builder.element("bandwidth") { directions.each { |(direction, attributes)| empty(builder, direction, attributes) } }
      end

      private def self.write_data_disks(builder : XML::Builder, options : Options) : Nil
        options.data_disks.each do |disk|
          raise Error.new("#{disk.name.inspect} isn't a disk name Hot Dish uses") unless disk.name.matches?(DATA_DISK_NAME)
          raise Error.new("#{disk.target.inspect} isn't a disk device Hot Dish uses") unless disk.target.matches?(DATA_DISK_TARGET)
          builder.element("disk", {"type" => "file", "device" => "disk"}) do
            empty(builder, "driver", {"name" => "qemu", "type" => "qcow2", "discard" => "unmap"})
            empty(builder, "source", {"file" => disk.path})
            empty(builder, "target", {"dev" => disk.target, "bus" => "virtio"})
            text(builder, "serial", disk.name)
          end
        end
      end

      private def self.write_interface(devices : XML::Node, builder : XML::Builder, options : Options) : Nil
        node = devices.xpath_node("interface")
        model = choose(node.try(&.xpath_node("model")).try(&.["type"]?), {"virtio", "e1000", "e1000e", "rtl8139"}, "virtio")
        interface = options.interface
        builder.element("interface", {"type" => interface.kind}) do
          empty(builder, "mac", {"address" => options.mac})
          empty(builder, "source", {interface.kind => interface.source})
          write_bandwidth(node, builder, options)
          empty(builder, "model", {"type" => model})
          if ip = interface.filter_ip
            builder.element("filterref", {"filter" => "clean-traffic"}) do
              empty(builder, "parameter", {"name" => "IP", "value" => ip})
            end
          end
        end
      end
    end
  end
end
