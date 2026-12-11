require "json"
require "../../host/types"
require "../params"

module Hotdish
  module Web
    module Presenters
      module HardwarePresenter
        record Report, hardware : HostTypes::Hardware, at : Int64?

        def self.load(host_id : Int64) : Report?
          row = Hotdish.db.reader.query_one?("SELECT hardware_json, hardware_at FROM hosts WHERE id = ?", host_id, as: {String?, Int64?})
          return unless row
          json, at = row
          return unless json
          Report.new(HostTypes::Hardware.from_json(json), at)
        rescue JSON::ParseException | JSON::SerializableError
          nil
        end

        def self.cpu_model(model : String?) : String?
          text = model.try(&.strip) || return
          text = text.gsub(/\((R|TM|tm|r)\)/, "").gsub(/\s*@.*\z/, "").gsub(/\b\d+-Core\b/i, "")
          text = text.gsub(/\b(Processor|CPU)\b/, "").squeeze(' ').strip
          text.empty? ? nil : text
        end

        def self.ghz(mhz : Float64) : String
          "#{(mhz / 1000.0).round(1)} GHz"
        end

        def self.count(value : Int32, one : String, many : String) : String
          "#{value} #{value == 1 ? one : many}"
        end

        def self.cpu_text(hw : HostTypes::Hardware) : String?
          parts = [] of String
          cpu_model(hw.cpu_model).try { |model| parts << model }
          hw.sockets.try { |value| parts << count(value, "socket", "sockets") }
          hw.cores.try { |value| parts << count(value, "core", "cores") }
          hw.threads.try { |value| parts << count(value, "thread", "threads") }
          if max = hw.max_mhz
            parts << "up to #{ghz(max)}"
          elsif base = hw.base_mhz
            parts << ghz(base)
          end
          case hw.virtualization
          when true  then parts << "virtualization on"
          when false then parts << "virtualization off"
          end
          parts.empty? ? nil : parts.join(", ")
        end

        def self.machine_text(hw : HostTypes::Hardware) : String?
          vendor = hw.sys_vendor || hw.board_vendor
          product = hw.product_name
          board = hw.board_name
          main = [vendor, product].compact.join(" ").presence
          if main && board && board != product
            "#{main}, board #{board}"
          else
            main || board
          end
        end

        def self.bios_text(hw : HostTypes::Hardware) : String?
          [hw.bios_version, hw.bios_date].compact.join(", ").presence
        end

        def self.memory_text(hw : HostTypes::Hardware) : String?
          parts = [] of String
          hw.memory_total_bytes.try { |total| parts << Params.size_text(total // (1024 * 1024)) }
          if dimms = hw.dimm_count
            kind = hw.memory_type
            speed = hw.memory_speed_mts
            module_text = kind ? (speed ? "#{kind}-#{speed}" : kind) : (speed ? "#{speed} MT/s" : "modules")
            module_text = "#{module_text} ECC" if hw.ecc == true
            parts << "#{dimms} x #{module_text}"
          elsif hw.ecc == true
            parts << "ECC"
          end
          parts << "no ECC" if hw.ecc == false
          parts.empty? ? nil : parts.join(", ")
        end

        def self.disk_type(disk : HostTypes::HardwareDisk) : String
          return "NVMe SSD" if disk.nvme
          case disk.rotational
          when true  then "HDD"
          when false then "SSD"
          else            "-"
          end
        end

        def self.speed_text(nic : HostTypes::HardwareNic) : String
          if mbps = nic.speed_mbps
            return mbps >= 1000 ? "#{(mbps / 1000.0).round(1).to_s.chomp(".0")} Gb/s" : "#{mbps} Mb/s"
          end
          nic.up == false ? "Down" : "-"
        end

        def self.gpu_text(gpu : HostTypes::HardwareGpu) : String
          gpu.name || "#{gpu.vendor_id}:#{gpu.device_id}"
        end
      end
    end
  end
end
