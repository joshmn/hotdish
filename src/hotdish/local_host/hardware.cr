require "../host"
require "../shell"

module Hotdish
  class LocalHost < Host
    class HardwareProbe
      SKIPPED_BLOCK = %w(loop ram zram dm- nbd sr md fd)
      PLACEHOLDERS  = ["To Be Filled By O.E.M.", "Default string", "Not Specified", "System Product Name", "System manufacturer", "O.E.M.", "None"]
      MEMORY_TYPES  = {
        0x0F => "SDRAM", 0x12 => "DDR", 0x13 => "DDR2", 0x18 => "DDR3", 0x1A => "DDR4",
        0x1B => "LPDDR", 0x1C => "LPDDR2", 0x1D => "LPDDR3", 0x1E => "LPDDR4", 0x22 => "DDR5", 0x23 => "LPDDR5",
      }

      property sys_root : String = "/sys"
      property proc_root : String = "/proc"
      property kvm_device : String = "/dev/kvm"
      property lspci : String? = Process.find_executable("lspci")

      def probe : HostTypes::Hardware
        cpu = cpu_facts
        memory = dimms
        HostTypes::Hardware.new(
          cpu_model: cpu[:model],
          sockets: cpu[:sockets],
          cores: cpu[:cores],
          threads: cpu[:threads],
          base_mhz: freq_mhz("base_frequency"),
          max_mhz: freq_mhz("cpuinfo_max_freq"),
          virtualization: cpu[:flags].try { |flags| (flags.includes?("vmx") || flags.includes?("svm")) && File.exists?(kvm_device) },
          sys_vendor: dmi("sys_vendor"),
          product_name: dmi("product_name"),
          board_vendor: dmi("board_vendor"),
          board_name: dmi("board_name"),
          bios_version: dmi("bios_version"),
          bios_date: dmi("bios_date"),
          memory_total_bytes: memory_total,
          dimm_count: memory[:count],
          memory_type: memory[:type],
          memory_speed_mts: memory[:speed],
          ecc: ecc(memory[:width_ecc]),
          disks: disks,
          nics: nics,
          gpus: gpus
        )
      end

      def cpu_facts : NamedTuple(model: String?, sockets: Int32?, cores: Int32?, threads: Int32?, flags: Array(String)?)
        text = read(File.join(proc_root, "cpuinfo")) || return {model: nil, sockets: nil, cores: nil, threads: nil, flags: nil}
        HardwareProbe.parse_cpuinfo(text)
      end

      def self.parse_cpuinfo(text : String) : NamedTuple(model: String?, sockets: Int32?, cores: Int32?, threads: Int32?, flags: Array(String)?)
        model = nil
        flags = nil
        threads = 0
        sockets = Set(String).new
        cores_per = nil
        text.each_line do |line|
          key, separator, value = line.partition(":")
          next if separator.empty?
          value = value.strip
          case key.strip
          when "processor"   then threads += 1
          when "model name"  then model ||= value.presence
          when "physical id" then sockets << value
          when "cpu cores"   then cores_per ||= value.to_i?
          when "flags"       then flags ||= value.split
          end
        end
        socket_count = sockets.empty? ? (threads > 0 ? 1 : nil) : sockets.size
        cores = cores_per && socket_count ? cores_per * socket_count : nil
        {model: model, sockets: socket_count, cores: cores, threads: threads > 0 ? threads : nil, flags: flags}
      end

      def numa_nodes : Array(HostTypes::NumaNode)
        dir = File.join(sys_root, "devices", "system", "node")
        names = Dir.children(dir) rescue [] of String
        nodes = names.compact_map do |entry|
          id = entry.match(/\Anode(\d{1,5})\z/).try(&.[1].to_i) || next
          cpus = HostTypes::CpuList.parse(read(File.join(dir, entry, "cpulist"))) || next
          memory = read(File.join(dir, entry, "meminfo")).try { |text| HardwareProbe.node_memory_mb(text) } || 0_i64
          HostTypes::NumaNode.new(id, HostTypes::CpuList.format(cpus), memory)
        end
        nodes.sort_by(&.id)
      end

      def self.node_memory_mb(text : String) : Int64?
        line = text.lines.find(&.includes?("MemTotal:")) || return
        line.split(':', 2)[1]?.try(&.split.first?).try(&.to_i64?).try { |kilobytes| kilobytes // 1024 }
      end

      def freq_mhz(file : String) : Float64?
        read(File.join(sys_root, "devices", "system", "cpu", "cpu0", "cpufreq", file)).try(&.to_f?).try { |khz| khz > 0 ? khz / 1000.0 : nil }
      end

      def dmi(field : String) : String?
        value = read(File.join(sys_root, "class", "dmi", "id", field)) || return
        PLACEHOLDERS.includes?(value) ? nil : value
      end

      def memory_total : Int64?
        text = read(File.join(proc_root, "meminfo")) || return
        line = text.lines.find(&.starts_with?("MemTotal:")) || return
        line.split[1]?.try(&.to_i64?).try { |kb| kb * 1024 }
      end

      def dimms : NamedTuple(count: Int32?, type: String?, speed: Int32?, width_ecc: Bool?)
        dir = File.join(sys_root, "firmware", "dmi", "entries")
        entries = Dir.children(dir).select(&.starts_with?("17-")) rescue [] of String
        modules = entries.compact_map { |entry| raw(File.join(dir, entry, "raw")).try { |bytes| HardwareProbe.parse_type17(bytes) } }
        installed = modules.select { |item| item[:size_mb] > 0 }
        return {count: nil, type: nil, speed: nil, width_ecc: nil} if installed.empty?
        types = installed.compact_map(&.[:type]).uniq
        speeds = installed.compact_map(&.[:speed])
        widths = installed.compact_map(&.[:ecc_width])
        {count: installed.size, type: types.size == 1 ? types.first : nil, speed: speeds.empty? ? nil : speeds.min, width_ecc: widths.empty? ? nil : widths.all?}
      end

      def self.parse_type17(bytes : Bytes) : NamedTuple(size_mb: Int64, type: String?, speed: Int32?, ecc_width: Bool?)?
        return unless bytes.size >= 0x15 && bytes[0] == 17
        length = bytes[1].to_i
        size = word(bytes, 0x0C)
        size_mb = case size
                  when 0, nil then 0_i64
                  when 0xFFFF then -1_i64
                  when 0x7FFF then (length >= 0x20 ? dword(bytes, 0x1C).try(&.to_i64) : nil) || -1_i64
                  else             (size & 0x8000) != 0 ? ((size & 0x7FFF) // 1024).to_i64 : size.to_i64
                  end
        type = MEMORY_TYPES[bytes[0x12].to_i]?
        speed = length >= 0x17 ? word(bytes, 0x15).try { |value| value > 0 && value != 0xFFFF ? value : nil } : nil
        total_width = word(bytes, 0x08)
        data_width = word(bytes, 0x0A)
        ecc_width = total_width && data_width && total_width != 0xFFFF && data_width != 0xFFFF && data_width > 0 ? total_width > data_width : nil
        {size_mb: size_mb, type: type, speed: speed, ecc_width: ecc_width}
      end

      def ecc(width_ecc : Bool?) : Bool?
        dir = File.join(sys_root, "firmware", "dmi", "entries")
        entries = Dir.children(dir).select(&.starts_with?("16-")) rescue [] of String
        kinds = entries.compact_map { |entry| raw(File.join(dir, entry, "raw")).try { |bytes| HardwareProbe.parse_type16(bytes) } }
        return width_ecc if kinds.empty?
        kinds.any?
      end

      def self.parse_type16(bytes : Bytes) : Bool?
        return unless bytes.size > 0x06 && bytes[0] == 16
        case bytes[0x06]
        when 0x03       then false
        when 0x04..0x07 then true
        else                 nil
        end
      end

      def disks : Array(HostTypes::HardwareDisk)
        dir = File.join(sys_root, "block")
        names = Dir.children(dir).sort rescue [] of String
        names.reject { |name| SKIPPED_BLOCK.any? { |prefix| name.starts_with?(prefix) } }.map do |name|
          base = File.join(dir, name)
          sectors = read(File.join(base, "size")).try(&.to_i64?)
          rotational = read(File.join(base, "queue", "rotational")).try { |value| value == "1" }
          HostTypes::HardwareDisk.new(
            name: name,
            model: read(File.join(base, "device", "model")),
            size_bytes: sectors ? sectors * 512 : nil,
            rotational: rotational,
            nvme: name.starts_with?("nvme"),
            serial: read(File.join(base, "device", "serial"))
          )
        end
      end

      def nics : Array(HostTypes::HardwareNic)
        dir = File.join(sys_root, "class", "net")
        names = Dir.children(dir).sort rescue [] of String
        names.select { |name| File.exists?(File.join(dir, name, "device")) }.map do |name|
          base = File.join(dir, name)
          speed = read(File.join(base, "speed")).try(&.to_i?).try { |value| value > 0 ? value : nil }
          driver = begin
            File.basename(File.realpath(File.join(base, "device", "driver")))
          rescue File::Error
            nil
          end
          state = read(File.join(base, "operstate"))
          HostTypes::HardwareNic.new(
            name: name,
            mac: read(File.join(base, "address")),
            speed_mbps: speed,
            driver: driver,
            up: state ? state == "up" : nil
          )
        end
      end

      def gpus : Array(HostTypes::HardwareGpu)
        dir = File.join(sys_root, "bus", "pci", "devices")
        addresses = Dir.children(dir).sort rescue [] of String
        found = addresses.select { |address| read(File.join(dir, address, "class")).try(&.starts_with?("0x03")) }
        return [] of HostTypes::HardwareGpu if found.empty?
        names = gpu_names
        found.map do |address|
          vendor = read(File.join(dir, address, "vendor")).try(&.lchop("0x")) || ""
          device = read(File.join(dir, address, "device")).try(&.lchop("0x")) || ""
          HostTypes::HardwareGpu.new(address: address, vendor_id: vendor, device_id: device, name: names[address.sub(/\A0000:/, "")]? || names[address]?)
        end
      end

      def gpu_names : Hash(String, String)
        binary = lspci || return {} of String => String
        result = Shell.run(binary, ["-mm"], timeout: 5.seconds)
        result.success? ? HardwareProbe.parse_lspci(result.stdout) : {} of String => String
      rescue
        {} of String => String
      end

      def self.parse_lspci(text : String) : Hash(String, String)
        names = {} of String => String
        text.each_line do |line|
          slot = line.split(' ', 2).first?
          next unless slot
          fields = line.scan(/"([^"]*)"/).map(&.[1])
          next unless fields.size >= 3
          next unless fields[0].downcase.matches?(/vga|3d|display/)
          names[slot] = "#{fields[1]} #{fields[2]}".strip
        end
        names
      end

      private def read(path : String) : String?
        File.read(path).strip.presence
      rescue File::Error | IO::Error
        nil
      end

      private def raw(path : String) : Bytes?
        File.open(path, "rb") { |file| file.getb_to_end }
      rescue File::Error | IO::Error
        nil
      end

      private def self.word(bytes : Bytes, offset : Int32) : Int32?
        return unless bytes.size >= offset + 2
        bytes[offset].to_i | (bytes[offset + 1].to_i << 8)
      end

      private def self.dword(bytes : Bytes, offset : Int32) : Int64?
        return unless bytes.size >= offset + 4
        bytes[offset].to_i64 | (bytes[offset + 1].to_i64 << 8) | (bytes[offset + 2].to_i64 << 16) | (bytes[offset + 3].to_i64 << 24)
      end
    end
  end
end
