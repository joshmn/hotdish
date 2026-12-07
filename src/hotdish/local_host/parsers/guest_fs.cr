require "json"
require "../../host"
require "./df"

module Hotdish
  class LocalHost < Host
    module Parsers
      module GuestFs
        def self.parse(reply : JSON::Any) : Array(HostTypes::GuestFilesystem)?
          entries = reply.as_a? || return
          sized = entries.compact_map { |entry| sized(entry) }
          return if sized.empty?
          by_device = {} of String => HostTypes::GuestFilesystem
          sized.each do |(device, found)|
            next if skipped?(found)
            kept = by_device[device]?
            by_device[device] = found if kept.nil? || found.mount.size < kept.mount.size
          end
          by_device.values.sort_by!(&.mount)
        end

        private def self.sized(entry : JSON::Any) : {String, HostTypes::GuestFilesystem}?
          mount = entry["mountpoint"]?.try(&.as_s?) || return
          total = number(entry["total-bytes"]?) || return
          used = number(entry["used-bytes"]?) || return
          device = entry["name"]?.try(&.as_s?).presence || mount
          {device, HostTypes::GuestFilesystem.new(mount, entry["type"]?.try(&.as_s?) || "", total, used)}
        end

        private def self.skipped?(filesystem : HostTypes::GuestFilesystem) : Bool
          filesystem.total_bytes <= 0 || Df::IGNORED_TYPES.includes?(filesystem.type) || filesystem.mount.starts_with?("/snap/")
        end

        private def self.number(value : JSON::Any?) : Int64?
          return unless value
          value.as_i64? || value.as_f?.try(&.to_i64)
        end
      end

      module Du
        def self.parse(text : String) : Hash(String, Int64)
          sizes = {} of String => Int64
          text.each_line do |line|
            amount, separator, path = line.partition('\t')
            next if separator.empty?
            bytes = amount.strip.to_i64? || next
            sizes[path.strip] = bytes
          end
          sizes
        end
      end
    end
  end
end
