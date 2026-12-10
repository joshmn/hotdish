require "html"
require "uri"
require "./records"
require "./vm_presenter"
require "../../os_profiles"
require "../../vms/guest_os"

module Hotdish
  module Web
    module Presenters
      module VmList
        SORTS        = ["name", "state", "host", "size", "cpu", "last_backup"]
        BACKUPS      = ["failed", "never", "stale"]
        VIEWS        = ["running", "stopped", "attention"]
        STALE_AFTER  = 2_i64 * 86_400
        SINCE_STATES = ["shut_off", "failed", "crashed"]

        record Params,
          q : String = "",
          host : Int64? = nil,
          state : String = "",
          view : String = "all",
          system : String = "",
          backups : String = "",
          sort : String = "name",
          dir : String = "asc" do
          def self.from(source : HTTP::Params) : Params
            view = source["view"]?.try(&.strip) || "all"
            backups = source["backups"]?.try(&.strip) || ""
            sort = source["sort"]?.try(&.strip) || "name"
            dir = source["dir"]?.try(&.strip) || "asc"
            new(
              q: source["q"]?.try(&.strip) || "",
              host: source["host"]?.try(&.to_i64?),
              state: source["state"]?.try(&.strip) || "",
              view: VIEWS.includes?(view) ? view : "all",
              system: source["system"]?.try(&.strip) || "",
              backups: BACKUPS.includes?(backups) ? backups : "",
              sort: SORTS.includes?(sort) ? sort : "name",
              dir: dir == "desc" ? "desc" : "asc"
            )
          end

          def filtered? : Bool
            !q.empty? || !host.nil? || !state.empty? || !system.empty? || !backups.empty? || view != "all"
          end

          def default_sort? : Bool
            sort == "name" && dir == "asc"
          end

          def filters : Hash(String, String)
            found = {} of String => String
            found["q"] = q unless q.empty?
            found["host"] = host.to_s if host
            found["state"] = state unless state.empty?
            found["system"] = system unless system.empty?
            found["backups"] = backups unless backups.empty?
            found["view"] = view unless view == "all"
            found
          end

          def to_h : Hash(String, String)
            found = filters
            unless default_sort?
              found["sort"] = sort
              found["dir"] = dir
            end
            found
          end

          def path : String
            found = to_h
            found.empty? ? "/vms" : "/vms?#{HTTP::Params.encode(found)}"
          end

          def tab_path(key : String) : String
            copy_with(view: key).path
          end

          def sort_path(column : String) : String
            copy_with(sort: column, dir: next_dir(column)).path
          end

          def next_dir(column : String) : String
            sort == column && dir == "asc" ? "desc" : "asc"
          end

          def sorted_by?(column : String) : Bool
            sort == column
          end

          def aria_sort(column : String) : String
            return "" unless sorted_by?(column)
            %( aria-sort="#{dir == "desc" ? "descending" : "ascending"}")
          end
        end

        def self.sort_link(list : Params, column : String, label : String) : String
          active = list.sorted_by?(column)
          classes = active ? "link-body-emphasis text-decoration-none dropdown-toggle fw-semibold" : "link-body-emphasis text-decoration-none"
          hint = active ? %(<span class="visually-hidden">, sorted #{list.dir == "desc" ? "descending" : "ascending"}</span>) : ""
          link = %(<a class="#{classes}" href="#{HTML.escape(list.sort_path(column))}">#{label}#{hint}</a>)
          active && list.dir == "asc" ? %(<span class="dropup">#{link}</span>) : link
        end

        def self.os_label(row : VmRow, labels : Hash(Int64, String) = {} of Int64 => String) : String
          labels[row.vm.image_id]? || begin
            if Hotdish::VMs::GuestOs::ISO_IMAGES.includes?(row.image_name)
              "Installed from an ISO"
            else
              Hotdish::OsProfiles.for_image?(row.image_name).try(&.label) || row.image_name
            end
          end
        end

        def self.systems(rows : Array(VmRow), labels : Hash(Int64, String) = {} of Int64 => String) : Array(String)
          rows.map { |row| os_label(row, labels) }.uniq!.sort_by!(&.downcase)
        end

        def self.cpu(row : VmRow) : Float64?
          return nil unless row.state == "running"
          row.stats.try(&.cpu_percent)
        end

        def self.state_label(row : VmRow) : String
          row.state == "shut_off" ? "stopped" : row.state.tr("_", " ")
        end

        def self.match?(row : VmRow, params : Params, labels : Hash(Int64, String) = {} of Int64 => String, now : Int64 = Time.utc.to_unix) : Bool
          return false unless params.state.empty? || row.state == params.state
          return false unless params.host.nil? || row.vm.host_id == params.host
          return false unless VMPresenter.view_match?(row, params.view) && query_match?(row, params.q)
          return false unless params.system.empty? || os_label(row, labels) == params.system
          backups_match?(row, params.backups, now)
        end

        def self.query_match?(row : VmRow, query : String) : Bool
          return true if VMPresenter.query_match?(row, query)
          row.vm.notes.downcase.includes?(query.downcase)
        end

        BACKUP_LABELS = {"" => "Any", "failed" => "Last one failed", "never" => "Never backed up", "stale" => "Older than 2 days"}

        def self.backup_label(filter : String) : String
          BACKUP_LABELS[filter]? || "Any"
        end

        def self.failed_at(vm_ids : Array(Int64)) : Hash(Int64, Int64)
          found = {} of Int64 => Int64
          return found if vm_ids.empty?
          marks = vm_ids.map { "?" }.join(", ")
          args = vm_ids.map(&.as(DB::Any))
          sql = "SELECT vm_id, COALESCE(finished_at, started_at) FROM backups WHERE status = 'failed' AND id IN (SELECT MAX(id) FROM backups WHERE kind != 'database' AND status != 'pruned' AND vm_id IN (#{marks}) GROUP BY vm_id)"
          Hotdish.db.reader.query(sql, args: args) do |rs|
            rs.each { found[rs.read(Int64)] = rs.read(Int64) }
          end
          found
        end

        def self.backups_match?(row : VmRow, filter : String, now : Int64) : Bool
          case filter
          when "failed" then row.backup_failed
          when "never"  then row.last_backup.nil?
          when "stale"  then (last = row.last_backup) ? last < now - STALE_AFTER : false
          else               true
          end
        end

        def self.filter(rows : Array(VmRow), params : Params, labels : Hash(Int64, String) = {} of Int64 => String, now : Int64 = Time.utc.to_unix) : Array(VmRow)
          rows.select { |row| match?(row, params, labels, now) }
        end

        def self.sort(rows : Array(VmRow), params : Params) : Array(VmRow)
          sign = params.dir == "desc" ? -1 : 1
          rows.sort do |a, b|
            primary = compare(a, b, params.sort, sign)
            primary == 0 ? name_order(a, b) : primary
          end
        end

        def self.compare(a : VmRow, b : VmRow, column : String, sign : Int32) : Int32
          case column
          when "state"       then sign * (state_label(a) <=> state_label(b))
          when "host"        then sign * (a.host_name.downcase <=> b.host_name.downcase)
          when "size"        then sign * (size_key(a) <=> size_key(b))
          when "cpu"         then missing_last(cpu(a), cpu(b), sign)
          when "last_backup" then missing_last(a.last_backup, b.last_backup, sign)
          else                    sign * name_order(a, b)
          end
        end

        def self.name_order(a : VmRow, b : VmRow) : Int32
          a.vm.name.downcase <=> b.vm.name.downcase
        end

        def self.size_key(row : VmRow) : {Int32, Int64, Int64}
          {row.vm.vcpus, row.vm.ram_mb, row.vm.disk_gb}
        end

        def self.missing_last(a : Int | Float | Nil, b : Int | Float | Nil, sign : Int32) : Int32
          return 0 if a.nil? && b.nil?
          return 1 if a.nil?
          return -1 if b.nil?
          sign * ((a <=> b) || 0)
        end

        def self.state_note(state : String, since : Int64?, now : Int64 = Time.utc.to_unix) : String?
          return nil unless since
          return "since #{date(since, now)}" if SINCE_STATES.includes?(state)
          "for #{span(now - since)}"
        end

        def self.span(seconds : Int64) : String
          seconds = 0_i64 if seconds < 0
          if seconds < 60
            "less than a minute"
          elsif seconds < 3600
            "#{seconds // 60} min"
          elsif seconds < 86_400
            "#{seconds // 3600} h"
          else
            days = seconds // 86_400
            days == 1 ? "1 day" : "#{days} days"
          end
        end

        def self.date(unix : Int64, now : Int64) : String
          moment = Time.unix(unix).to_local
          same_year = moment.year == Time.unix(now).to_local.year
          moment.to_s(same_year ? "%b %-d" : "%b %-d, %Y")
        end
      end
    end
  end
end
