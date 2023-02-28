require "log"
require "../core"
require "../s3/s3"

module Hotdish
  module Backups
    Log = ::Log.for("backups")

    class Error < Exception
    end

    class NotFound < Error
    end

    class ValidationError < Error
    end

    class ProtectedError < Error
    end

    class CapacityError < Error
    end

    class Unavailable < Error
    end

    module Tools
      class_property zstd : String = "zstd"
      class_property age : String = "age"
      class_property qemu_img : String = "qemu-img"
      class_property poll_interval : Time::Span = 1.second
      class_property ping_interval : Time::Span = 5.seconds
    end

    GIB = 1024_i64 * 1024 * 1024

    def self.human_bytes(value : Int) : String
      units = ["B", "KiB", "MiB", "GiB", "TiB"]
      size = value.to_f
      unit = 0
      while size >= 1024 && unit < units.size - 1
        size /= 1024
        unit += 1
      end
      unit == 0 ? "#{size.to_i} B" : "#{size.round(1)} #{units[unit]}"
    end

    def self.resolve_virt_type(virt_type : String) : String
      case virt_type
      when "kvm", "qemu" then virt_type
      else                    File.exists?("/dev/kvm") ? "kvm" : "qemu"
      end
    end

    def self.ping_timeout(virt_type : String) : Time::Span
      resolve_virt_type(virt_type) == "kvm" ? 5.minutes : 20.minutes
    end
  end
end
