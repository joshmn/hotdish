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

      def self.vm_config(name : String, json : JSON::Any) : String
        lines = [] of String
        saved = json["config"]["saved"]
        mode = saved["cpu_mode"].as_s
        lines << "cpu model for #{name}: #{mode}#{json["config"]["kvm"]?.try(&.as_bool?) == false ? " (this host has no kvm, so vms get qemu's max cpu)" : ""}"
        json["placement"]?.try(&.["label"]?).try(&.as_s?).try { |label| lines << "cpu placement: #{label.downcase}" }
        lines << "watchdog: #{saved["watchdog"]?.try(&.as_bool?) ? "on" : "off"}"
        lines << "give freed memory back: #{saved["return_memory"]?.try(&.as_bool?) ? "on" : "off"}"
        lines << "start with the host: #{json["config"]["autostart"]?.try(&.as_bool?) == false ? "no" : "yes"}"
        lines << vm_dns(name, json)
        changes = json["pending"]?.try(&.["changes"]?).try(&.as_a?) || [] of JSON::Any
        if changes.empty?
          lines << "nothing is waiting on a restart"
        else
          lines << "waiting on a restart:"
          changes.each { |change| lines << "#{change["label"].as_s.downcase}: #{change["before"].as_s} now, #{change["after"].as_s} after the restart" }
        end
        restart = json["restart"]?.try(&.as_h?)
        if restart && (run_at = restart["run_at"]?.try(&.as_i64?))
          lines << "restart scheduled for #{Time.unix(run_at).to_local.to_s("%Y-%m-%d %H:%M %Z")}, set by #{restart["actor"]?.try(&.as_s?) || "someone"}"
          restart["last_error"]?.try(&.as_s?).try { |problem| lines << "last attempt failed: #{problem}" }
        end
        json["notes"]?.try(&.as_a?).try(&.each { |note| lines << note.as_s })
        lines.join('\n')
      end

      def self.vm_dns(name : String, json : JSON::Any) : String
        dns = json["dns"]?
        servers = dns.try(&.as_h?).try(&.["servers"]?).try(&.as_a?).try(&.map(&.as_s)) || [] of String
        listed = servers.empty? ? "none" : servers.join(", ")
        own = dns.try(&.as_h?).try(&.["override"]?).try(&.as_a?)
        own ? "dns servers for #{name}: #{listed} (set on this vm)" : "dns servers for #{name}: #{listed} (from the address range)"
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
          [cell(machine, "name"), cell(machine, "status", "state"), cell(machine, "ip_address", "ip"), cell(machine, "ipv6_address"), cell(machine, "tailscale_ip"), cell(machine, "vcpus", "cpu"), megabytes(machine, "ram_mb"), (number(machine, "disk_total_gb") ? gigabytes(machine, "disk_total_gb") : gigabytes(machine, "disk_gb")), cell(machine, "host", "host_name", "host_id"), cell(machine, "os")]
        end
        Table.render(["name", "state", "ip", "ipv6", "tailscale", "cpu", "ram", "disk", "host", "os"], rows)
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

      def self.snapshot_schedule(json : JSON::Any, name : String) : String
        custom = field(json, "custom").try(&.as_bool?) || false
        overrides = field(json, "overrides").try(&.as_h?) || {} of String => JSON::Any
        changed = overrides.compact_map { |key, value| value.raw.nil? ? nil : key.tr("_", " ") }
        lines = [custom ? "#{name} has its own snapshot schedule (changed: #{changed.join(", ")})" : "#{name} uses the snapshot defaults"]
        lines.concat(schedule_lines(field(json, "schedule")))
        next_at = number(json, "next_at")
        lines << "next one   #{time(json, "next_at")}" if next_at
        if run = field(json, "last_run")
          unless run.raw.nil?
            reason = cell(run, "reason")
            lines << "last run   #{cell(run, "status")}#{reason == "-" ? "" : ", #{reason}"}"
          end
        end
        lines.join("\n")
      end

      def self.snapshot_defaults(json : JSON::Any) : String
        (["snapshot defaults"] + schedule_lines(field(json, "defaults"))).join("\n")
      end

      def self.schedule_lines(schedule : JSON::Any?) : Array(String)
        return [] of String unless schedule
        frequency = cell(schedule, "frequency")
        hour = cell(schedule, "hour").rjust(2, '0')
        minute = cell(schedule, "minute").rjust(2, '0')
        days = ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"]
        when_text = case frequency
                    when "hourly" then "every hour at #{minute} past"
                    when "daily"  then "every day at #{hour}:#{minute}"
                    when "weekly" then "every #{days[number(schedule, "weekday").try(&.to_i) || 0]? || "sunday"} at #{hour}:#{minute}"
                    else               "off"
                    end
        age = cell(schedule, "max_age_days")
        space = cell(schedule, "max_gb")
        running = field(schedule, "running_only").try(&.as_bool?) ? "only while running" : "running or not"
        [
          "when       #{when_text}, #{running}",
          "keep       last #{cell(schedule, "keep")}",
          "max age    #{age == "0" ? "none" : "#{age} days"}",
          "max space  #{space == "0" ? "none" : "#{space} GB"}",
        ]
      end

      def self.audit(json : JSON::Any) : String
        rows = list(json, "entries").map do |entry|
          [time(entry, "ts"), cell(entry, "actor"), cell(entry, "action"), cell(entry, "target"), cell(entry, "result"), cell(entry, "source_ip")]
        end
        Table.render(["time", "actor", "action", "target", "result", "from"], rows)
      end

      def self.move_destinations(json : JSON::Any) : String
        rows = list(json, "destinations").map do |entry|
          usable = field(entry, "usable").try(&.as_bool?) || false
          [cell(entry, "name"), cell(entry, "free_addresses"), usable ? "yes" : cell(entry, "reason")]
        end
        from = json["host"]?.try(&.as_s?)
        head = from ? "#{json["vm"]?.try(&.as_s?) || "the vm"} is on #{from}. pass --to <host> to check a move.\n" : ""
        head + Table.render(["host", "free addresses", "can take it"], rows)
      end

      def self.move_plan(plan : JSON::Any) : String
        name = cell(plan, "vm_name")
        target = cell(plan, "target_name")
        lines = ["moving #{name} from #{cell(plan, "source_name")} to #{target}"]
        problems = field(plan, "problems").try(&.as_a?) || [] of JSON::Any
        unless problems.empty?
          lines << "it can't move yet:"
          problems.each { |problem| lines << (problem.as_s? || problem.to_s) }
          return lines.join("\n")
        end
        running = field(plan, "running").try(&.as_bool?) || false
        downtime = number(plan, "downtime_seconds").try(&.to_i64) || 0_i64
        measured = field(plan, "measured").try(&.as_bool?) || false
        rate = number(plan, "rate").try(&.to_i64) || 0_i64
        megabits = (rate * 8 / 1_000_000.0).round(1)
        lines << (running ? "downtime: about #{(downtime / 60.0).ceil.to_i} minutes" : "#{name} is off, so it stays off after the move")
        lines << "link: #{megabits} Mbit/s#{measured ? ", measured" : ", estimated"} over #{cell(plan, "via")}"
        lines << "new public ip: #{cell(plan, "address")} (was #{cell(plan, "old_address")})" unless plan["ipv6_only"]?.try(&.as_bool?)
        if block = plan["ipv6_block"]?.try(&.as_s?)
          lines << "new ipv6: a random address from #{block} (was #{cell(plan, "old_ipv6")})"
        end
        extras = field(plan, "old_extras").try(&.as_a?) || [] of JSON::Any
        lines << "extra addresses: #{extras.size} new ones from the same pool (was #{extras.map(&.to_s).join(", ")})" unless extras.empty?
        if plan["manual_network"]?.try(&.as_bool?)
          settings = ["address #{cell(plan, "address")}/#{cell(plan, "new_prefix")}"]
          settings << "gateway #{cell(plan, "new_gateway")}" unless cell(plan, "new_gateway") == "-"
          dns = field(plan, "new_dns").try(&.as_a?) || [] of JSON::Any
          settings << "dns #{dns.map(&.to_s).join(", ")}" unless dns.empty?
          lines << "hot dish can't write the new address into #{name}. after the move, set it from the console: #{settings.join(", ")}"
        end
        disks = field(plan, "disks").try(&.as_a?) || [] of JSON::Any
        disks.each do |disk|
          files = number(disk, "files").try(&.to_i64) || 1_i64
          bytes = (number(disk, "bytes").try(&.to_i64) || 0_i64) / 1_000_000_000.0
          lines << "disk #{cell(disk, "name")} (#{cell(disk, "target")}): #{bytes.round(1)} GB to copy#{files > 1 ? " in #{files} files" : ""}"
        end
        snapshots = field(plan, "snapshots").try(&.as_a?) || [] of JSON::Any
        lines << "snapshots that move with it: #{snapshots.map(&.to_s).join(", ")}" unless snapshots.empty?
        tailscale = cell(plan, "tailscale_ip")
        lines << (tailscale == "-" ? "not on tailscale" : "tailscale ip stays #{tailscale}")
        networks = field(plan, "private_networks").try(&.as_a?) || [] of JSON::Any
        lines << "will leave these private networks: #{networks.map(&.to_s).join(", ")}" unless networks.empty?
        lines << "firewall, backups, ssh keys, notes, monitoring and audit history move with it"
        lines.join("\n")
      end
    end
  end
end
