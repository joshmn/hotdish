require "json"
require "./size"
require "./table"

module Hotdish
  module CLI
    module Rows
      def self.list(json : JSON::Any, key : String) : Array(JSON::Any)
        if array = json.as_a?
          return array
        end
        hash = json.as_h? || return [] of JSON::Any
        if found = hash[key]?.try(&.as_a?)
          return found
        end
        hash.each_value { |value| return value.as_a if value.as_a? }
        [] of JSON::Any
      end

      def self.field(entry : JSON::Any, key : String) : JSON::Any?
        entry.as_h?.try(&.[key]?)
      end

      def self.cell(entry : JSON::Any, *keys : String) : String
        keys.each do |key|
          raw = field(entry, key).try(&.raw)
          case raw
          when String
            return raw unless raw.empty?
          when Bool
            return raw ? "yes" : "no"
          when Int64, Float64
            return raw.to_s
          end
        end
        "-"
      end

      def self.number(entry : JSON::Any, *keys : String) : Float64?
        keys.each do |key|
          raw = field(entry, key).try(&.raw)
          case raw
          when Int64   then return raw.to_f
          when Float64 then return raw
          end
        end
        nil
      end

      def self.megabytes(entry : JSON::Any, key : String) : String
        number(entry, key).try { |amount| Size.format_bytes(amount * 1024 * 1024) } || "-"
      end

      def self.gigabytes(entry : JSON::Any, key : String) : String
        number(entry, key).try { |amount| Size.format_bytes(amount * 1024 * 1024 * 1024) } || "-"
      end

      def self.time(entry : JSON::Any, *keys : String) : String
        number(entry, *keys).try { |stamp| Time.unix(stamp.to_i64).to_local.to_s("%Y-%m-%d %H:%M:%S") } || cell(entry, *keys)
      end

      def self.state(entry : JSON::Any) : String
        status = cell(entry, "status", "state")
        return status unless status == "-"
        online = field(entry, "online").try(&.as_bool?)
        online.nil? ? "-" : (online ? "online" : "offline")
      end

      def self.vms(json : JSON::Any) : String
        rows = list(json, "vms").map do |machine|
          [cell(machine, "name"), cell(machine, "status", "state"), cell(machine, "ip_address", "ip"), cell(machine, "tailscale_ip"), cell(machine, "vcpus", "cpu"), megabytes(machine, "ram_mb"), gigabytes(machine, "disk_gb"), cell(machine, "host", "host_name", "host_id")]
        end
        Table.render(["name", "state", "ip", "tailscale", "cpu", "ram", "disk", "host"], rows)
      end

      def self.hosts(json : JSON::Any) : String
        rows = list(json, "hosts").map do |host|
          [cell(host, "id"), cell(host, "name"), state(host), cell(host, "kind", "driver"), cell(host, "version"), cell(host, "vm_count", "vms"), cell(host, "accepts_new_vms")]
        end
        Table.render(["id", "name", "state", "kind", "version", "vms", "new vms"], rows)
      end

      def self.addresses(json : JSON::Any) : String
        rows = list(json, "ips").map do |address|
          [cell(address, "address"), cell(address, "state"), cell(address, "vm_name", "vm", "vm_id"), cell(address, "subnet", "subnet_id")]
        end
        Table.render(["address", "state", "vm", "subnet"], rows)
      end

      def self.backups(json : JSON::Any) : String
        rows = list(json, "backups").map do |backup|
          size = number(backup, "size_bytes", "size")
          duration = number(backup, "duration_seconds") || number(backup, "duration_ms").try { |millis| millis / 1000 }
          [cell(backup, "id"), time(backup, "created_at", "started_at", "ts"), cell(backup, "kind"), size ? Size.format_bytes(size) : "-", cell(backup, "status"), duration ? Size.format_duration(duration) : "-"]
        end
        Table.render(["id", "taken", "kind", "size", "state", "took"], rows)
      end

      def self.audit(json : JSON::Any) : String
        rows = list(json, "entries").map do |entry|
          [time(entry, "ts"), cell(entry, "actor"), cell(entry, "action"), cell(entry, "target"), cell(entry, "result")]
        end
        Table.render(["time", "actor", "action", "target", "result"], rows)
      end
    end
  end
end
