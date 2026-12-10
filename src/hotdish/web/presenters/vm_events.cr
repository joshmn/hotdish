require "json"
require "uri"
require "../helpers"
require "../params"
require "./vm_presenter"
require "./activity_text"

module Hotdish
  module Web
    module Presenters
      module VmEvents
        extend Helpers

        LIMIT        =        200
        DEFAULT_SPAN = 86_400_i64
        MAX_SPAN     = 120_i64 * 86_400

        ACTIONS = {
          "vm.start"          => "power",
          "vm.stop"           => "power",
          "vm.force_off"      => "power",
          "vm.reboot"         => "power",
          "vm.restart"        => "power",
          "vm.resize"         => "resize",
          "vm.disk_add"       => "disk",
          "vm.disk_grow"      => "disk",
          "vm.disk_remove"    => "disk",
          "snapshot.created"  => "snapshot",
          "snapshot.reverted" => "snapshot",
          "vm.moved"          => "move",
          "backup.restored"   => "restore",
        }

        POWER_LABELS = {
          "vm.start"     => "Started",
          "vm.stop"      => "Stopped",
          "vm.force_off" => "Forced off",
          "vm.reboot"    => "Rebooted",
          "vm.restart"   => "Restarted",
        }

        class SpanError < Exception
        end

        @[JSON::Serializable::Options(emit_nulls: true)]
        record Event, ts : Int64, kind : String, label : String, href : String? do
          include JSON::Serializable
        end

        def self.window(from_text : String?, to_text : String?, now : Int64 = Time.utc.to_unix) : {Int64, Int64}
          to = parse_time(to_text, "to") || now
          from = parse_time(from_text, "from") || to - DEFAULT_SPAN
          raise SpanError.new("from has to be before to") unless from < to
          raise SpanError.new("the span can't be longer than 120 days") if to - from > MAX_SPAN
          {from, to}
        end

        private def self.parse_time(text : String?, name : String) : Int64?
          value = text.try(&.strip)
          return if value.nil? || value.empty?
          value.to_i64? || raise SpanError.new("#{name} has to be a unix timestamp in seconds")
        end

        def self.for(vm : Hotdish::VMs::VM, from : Int64, to : Int64) : Array(Event)
          events = [] of Event
          audit_events(vm, from, to, events)
          backup_events(vm, from, to, events)
          snapshot_run_events(vm, from, to, events)
          crash_events(vm, from, to, events)
          ordered = events.each_with_index.to_a.sort_by { |(event, index)| {event.ts, index} }.map(&.[0])
          ordered.size > LIMIT ? ordered.last(LIMIT) : ordered
        end

        private def self.audit_events(vm : Hotdish::VMs::VM, from : Int64, to : Int64, events : Array(Event)) : Nil
          marks = ACTIONS.keys.map { "?" }.join(", ")
          args = [vm.name, "vm:#{vm.name}", {from, vm.created_at}.max, to] of DB::Any
          ACTIONS.each_key { |action| args << action }
          Hotdish.db.reader.query_each(<<-SQL, args: args) do |rs|
            SELECT ts, actor, action, details FROM audit_log
            WHERE target IN (?, ?) AND ts >= ? AND ts <= ? AND result = 'ok' AND action IN (#{marks})
            ORDER BY id
            SQL
            ts = rs.read(Int64)
            actor = rs.read(String)
            action = rs.read(String)
            details = parse_details(rs.read(String))
            next if details["automatic"]? == "yes"
            next if action == "vm.restart" && details.has_key?("skipped")
            label = audit_label(action, actor, details)
            events << Event.new(ts, ACTIONS[action], label, audit_href(vm, action, details))
          end
        end

        private def self.parse_details(raw : String) : Hash(String, String)
          found = {} of String => String
          JSON.parse(raw).as_h?.try(&.each { |key, value| found[key] = value.as_s? || value.to_s })
          found
        rescue JSON::ParseException
          {} of String => String
        end

        private def self.by(actor : String) : String
          actor.empty? || actor == "system" ? "" : " by #{actor}"
        end

        private def self.gb(value : String?) : String?
          number = value.try(&.to_i64?)
          number && number > 0 ? "#{number} GB" : nil
        end

        private def self.audit_label(action : String, actor : String, details : Hash(String, String)) : String
          who = by(actor)
          POWER_LABELS[action]?.try { |text| return text + who }
          case action
          when "vm.resize"                   then resize_label(details, who)
          when "vm.disk_add", "vm.disk_grow" then disk_label(action == "vm.disk_add" ? "added" : "grown", details, who)
          when "vm.disk_remove"              then disk_label("removed", details, who)
          when "vm.moved"                    then "Moved#{details["to"]?.try { |host| " to #{host}" }}#{who}"
          when "backup.restored"             then details["mode"]? == "new" ? "Created from a backup#{who}" : "Restored from a backup#{who}"
          else                                    snapshot_label(action, details, who)
          end
        end

        private def self.snapshot_label(action : String, details : Hash(String, String), who : String) : String
          name = details["snapshot"]?.try { |value| " #{value}" }
          action == "snapshot.reverted" ? "Rolled back to snapshot#{name}#{who}" : "Snapshot#{name} taken#{who}"
        end

        private def self.disk_label(verb : String, details : Hash(String, String), who : String) : String
          name = details["disk"]?.presence
          size = gb(details["size_gb"]?)
          text = ["Disk", name, verb].compact.join(" ")
          text += verb == "grown" ? " to #{size}" : ", #{size}" if size && verb != "removed"
          text + who
        end

        private def self.resize_label(details : Hash(String, String), who : String) : String
          vcpus = details["vcpus"]?.try(&.to_i?)
          ram = details["ram_mb"]?.try(&.to_i64?)
          disk = gb(details["disk_gb"]?)
          parts = [] of String
          parts << "#{vcpus} vCPU" if vcpus && vcpus > 0
          parts << "#{Params.size_text(ram)} RAM" if ram && ram > 0
          if parts.empty?
            disk ? "Disk resized to #{disk}#{who}" : "Resized#{who}"
          else
            parts << "#{disk} disk" if disk
            "Resized to #{parts.join(", ")}#{who}"
          end
        end

        private def self.audit_href(vm : Hotdish::VMs::VM, action : String, details : Hash(String, String)) : String?
          if job = details["job_id"]?.try(&.to_i64?)
            return "/jobs/#{job}"
          end
          return VMPresenter.tab_path(vm.name, "protect") + "#backups" if action == "backup.restored"
          return VMPresenter.tab_path(vm.name, "protect") + "#restore-points" if action.starts_with?("snapshot.")
          nil
        end

        private def self.backup_events(vm : Hotdish::VMs::VM, from : Int64, to : Int64, events : Array(Event)) : Nil
          href = VMPresenter.tab_path(vm.name, "protect") + "#backups"
          Hotdish.db.reader.query_each(<<-SQL, vm.id, from, to) do |rs|
            SELECT finished_at, status, size_bytes, duration_ms, kind, started_at, error FROM backups
            WHERE vm_id = ? AND finished_at IS NOT NULL AND finished_at >= ? AND finished_at <= ? AND status IN ('succeeded', 'pruned', 'failed')
            SQL
            at = rs.read(Int64)
            status = rs.read(String)
            size = rs.read(Int64?)
            duration = rs.read(Int64?)
            kind = rs.read(String)
            started = rs.read(Int64)
            error = rs.read(String?)
            label = if status == "failed"
                      again = kind == "scheduled" ? ActivityText.retried_at(vm.id, started) : nil
                      again ? "Backup failed, retried at #{ActivityText.clock(again)} and worked" : ActivityText.failed_text("Backup", error)
                    else
                      text = "Backup finished"
                      text += ", #{bytes(size)}" if size && size > 0
                      text += " in #{ActivityText.took(duration // 1000)}" if duration && duration > 0
                      text
                    end
            events << Event.new(at, "backup", label, href)
          end
        end

        private def self.snapshot_run_events(vm : Hotdish::VMs::VM, from : Int64, to : Int64, events : Array(Event)) : Nil
          href = VMPresenter.tab_path(vm.name, "protect") + "#restore-points"
          Hotdish.db.reader.query_each(<<-SQL, vm.id, from, to) do |rs|
            SELECT COALESCE(finished_at, started_at), status, snapshot FROM snapshot_runs
            WHERE vm_id = ? AND status IN ('succeeded', 'failed') AND COALESCE(finished_at, started_at) >= ? AND COALESCE(finished_at, started_at) <= ?
            SQL
            at = rs.read(Int64)
            status = rs.read(String)
            name = rs.read(String?)
            label = if status == "failed"
                      "Automatic snapshot failed"
                    else
                      "Automatic snapshot#{name.try { |value| " #{value}" }} taken"
                    end
            events << Event.new(at, "snapshot", label, href)
          end
        end

        private def self.crash_events(vm : Hotdish::VMs::VM, from : Int64, to : Int64, events : Array(Event)) : Nil
          Hotdish.db.reader.query_each(<<-SQL, vm.id, from, to) do |rs|
            SELECT last_crash_at, last_crash_kind FROM vms
            WHERE id = ? AND last_crash_at IS NOT NULL AND last_crash_at >= ? AND last_crash_at <= ?
            SQL
            at = rs.read(Int64)
            kind = rs.read(String?)
            label = kind == "watchdog" ? "Stopped responding, restarted by its watchdog" : "Crashed and restarted"
            events << Event.new(at, "crash", label, nil)
          end
        end
      end
    end
  end
end
