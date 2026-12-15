require "uri"
require "http/params"
require "./records"
require "./vm_page"
require "./job_text"
require "./activity_text"
require "./job_subjects"
require "./snapshots_presenter"
require "./bandwidth_presenter"
require "./disk_use_presenter"
require "../../vms/service"
require "../../vms/systems"
require "../../vms/service/setup"
require "../../vms/service/config"
require "../../vms/pending"
require "../../vms/restarts"
require "../../vms/vm_dns"
require "./upcoming"
require "../../vms/limits"
require "../../vms/rescue"
require "../../vms/disks"
require "../../vms/iso_agent"
require "../../hosts"
require "../../snapshots"
require "../../monitoring/period"

module Hotdish
  module Web
    module Presenters
      module VMPresenter
        TABS = [
          {"overview", "Overview"}, {"monitoring", "Monitoring"}, {"console", "Console"}, {"network", "Network"}, {"protect", "Protect"}, {"settings", "Settings"},
        ]
        SIZE_PRESETS = [
          {"small", "Small", 1, "2G", "20G"}, {"medium", "Medium", 2, "4G", "40G"}, {"large", "Large", 4, "8G", "80G"},
        ]
        ACTIVITY_LIMIT = 10
        JOB_AUDITED    = [
          "vm.create", "vm.created", "vm.reinstalled", "vm.moved", "vm.ran_scripts", "vm.changed_ip", "vm.added_ip", "vm.removed_ip",
          "vm.rescued", "vm.rescue_booted", "vm.rescue_left", "vm.firewall", "vm.firewall.retry", "snapshot.created", "snapshot.create",
          "snapshot.delete", "snapshot.revert", "backup.complete", "backup.restored", "backup.restore",
        ]
        SETTINGS_SECTIONS = [
          {"details", "Details"}, {"resources", "Resources"}, {"access", "Access"}, {"setup", "VM setup"}, {"manage", "Move, reinstall, delete"},
        ]
        MOVED   = {"bandwidth" => {"monitoring", "bandwidth"}}
        RANGES  = Hotdish::Monitoring::Period.keys
        PERIODS = Hotdish::Monitoring::Period.labels.merge({Hotdish::Monitoring::Period::CUSTOM => "Custom range"})
        CHARTS  = [
          {"CPU usage", "percent", [{"CPU", "cpu"}]},
          {"Memory usage", "percent", [{"Memory", "mem"}]},
          {"Network", "bytes_per_second", [{"In", "net_rx"}, {"Out", "net_tx"}]},
          {"Disk", "bytes_per_second", [{"Read", "disk_read"}, {"Write", "disk_write"}]},
        ]
        OVERVIEW_RANGE  = "24h"
        OVERVIEW_RANGES = {"1h" => "1 h", "24h" => "24 h", "7d" => "7 d", "30d" => "30 d", "90d" => "90 d"}
        OVERVIEW_CHARTS = [
          {"CPU", "percent", [{"CPU", "cpu"}]},
          {"Network", "bytes_per_second", [{"out", "net_tx"}, {"in", "net_rx"}]},
        ]
        ADDRESS_LIMIT  = 512
        OUTPUT_SNIPPET = 500

        def self.current_json(vm : Hotdish::VMs::VM) : NamedTuple
          current = Hotdish::VMs::Repo.find?(vm.id) || vm
          VMPresenter.json(VMPresenter.rows([current]).first)
        end

        def self.path(name : String, suffix : String = "") : String
          "/vms/#{URI.encode_path_segment(name)}#{suffix}"
        end

        def self.tab_keys : Array(String)
          TABS.map(&.[0])
        end

        def self.tab?(tab : String?) : Bool
          !tab.nil? && (tab_keys.includes?(tab) || VmPage::TAB_ALIASES.has_key?(tab))
        end

        def self.tab_path(name : String, tab : String?, section : String? = nil) : String
          return path(name) unless tab && tab?(tab)
          return settings_path(name, "setup") if tab == "run"
          tab = VmPage::TAB_ALIASES.fetch(tab, tab)
          return settings_path(name, section) if tab == "settings"
          tab == "overview" ? path(name) : path(name, "/#{tab}")
        end

        def self.redirect_for(name : String, tab : String?, section : String?, query : URI::Params) : String?
          if tab.nil?
            legacy = query["tab"]? || return nil
            return path(name) unless tab?(legacy) || MOVED.has_key?(legacy)
            return canonical_path(name, legacy, query["section"]?, query)
          end
          return nil unless tab == "overview" || VmPage::TAB_ALIASES.has_key?(tab) || MOVED.has_key?(tab) || section == SETTINGS_SECTIONS.first[0]
          canonical_path(name, tab, section, query)
        end

        def self.page_exists?(tab : String?, section : String?) : Bool
          (tab.nil? || tab_keys.includes?(tab)) && (section.nil? || section_keys.includes?(section))
        end

        def self.canonical_path(name : String, tab : String, section : String?, query : URI::Params) : String
          rest = URI::Params.new
          query.each { |key, value| rest.add(key, value) unless key == "tab" || key == "section" || (key == "month" && MOVED.has_key?(tab)) }
          if moved = moved_path(name, tab, query["month"]?)
            base, hash, anchor = moved.partition('#')
            return rest.empty? ? moved : "#{base}#{base.includes?('?') ? '&' : '?'}#{rest}#{hash}#{anchor}"
          end
          base = tab_path(name, tab, section)
          rest.empty? ? base : "#{base}?#{rest}"
        end

        record SizeChoice, key : String, label : String, vcpus : Int32, ram : String, disk : String, others : Array(String), group : String do
          def text : String
            "#{vcpus} vCPU, #{ram.chomp("G").chomp("M")} #{ram.ends_with?("M") ? "MB" : "GB"}, #{disk.chomp("G")} GB"
          end

          def option_text : String
            return "#{label}: #{text}" if group == "standard"
            also = case others.size
                   when 0 then ""
                   when 1 then " and #{others.first}"
                   else        " and #{others.size} more"
                   end
            "#{text} (#{label.sub("Same as", "same as")}#{also})"
          end
        end

        def self.size_choices : Array(SizeChoice)
          rows = Hotdish.db.reader.query_all("SELECT name, vcpus, ram_mb, disk_gb FROM vms WHERE status IN ('ready', 'provisioning') ORDER BY name", as: {String, Int32, Int64, Int64})
          groups = rows.group_by { |(_name, cpus, ram_mb, disk_gb)| {cpus, ram_mb, disk_gb} }
          yours = groups.to_a.sort_by { |(size, _members)| {size[0], size[1], size[2]} }.map_with_index do |(size, members), index|
            names = members.map(&.[0])
            SizeChoice.new("same-#{index}", "Same as #{names.first}", size[0], Params.mb_label(size[1]), Params.gb_label(size[2]), names[1..], "yours")
          end
          standard = SIZE_PRESETS.map { |(key, label, cpus, ram, disk)| SizeChoice.new(key, label, cpus, ram, disk, [] of String, "standard") }
          yours + standard
        end

        def self.size_preset(vcpus : String, ram : String, disk : String, choices : Array(SizeChoice) = size_choices) : String
          found = choices.find { |choice| vcpus.strip == choice.vcpus.to_s && ram.strip.upcase == choice.ram && disk.strip.upcase == choice.disk }
          found ? found.key : "custom"
        end

        def self.view_match?(row : VmRow, view : String) : Bool
          case view
          when "running"   then row.state == "running"
          when "stopped"   then row.state == "shut_off"
          when "attention" then row.needs_attention?
          else                  true
          end
        end

        def self.query_match?(row : VmRow, query : String) : Bool
          return true if query.empty?
          needle = query.downcase
          vm = row.vm
          [vm.name, vm.ip_address, vm.ipv6_address, vm.tailscale_ip].any? { |value| value.try(&.downcase.includes?(needle)) }
        end

        def self.default_backup_text : String
          text = Hotdish::Backups::Schedule.default(0_i64).summary
          text.empty? ? text : text[0].upcase + text[1..]
        end

        def self.section_keys : Array(String)
          SETTINGS_SECTIONS.map(&.[0])
        end

        def self.settings_section(section : String?) : String
          section && section_keys.includes?(section) ? section : SETTINGS_SECTIONS.first[0]
        end

        def self.settings_path(name : String, section : String? = nil, anchor : String? = nil) : String
          section = settings_section(section)
          suffix = section == SETTINGS_SECTIONS.first[0] ? "/settings" : "/settings/#{section}"
          path(name, anchor ? "#{suffix}##{anchor}" : suffix)
        end

        def self.moved_path(name : String, tab : String, month : String? = nil) : String?
          target = MOVED[tab]? || return nil
          query = month ? "?#{HTTP::Params.encode({"month" => month})}" : ""
          path(name, "/#{target[0]}#{query}##{target[1]}")
        end

        def self.sentence(message : String?) : String
          text = (message || "no reason was given").strip
          return text if text.empty?
          text = text[0].upcase + text[1..] if capitalize?(text)
          text.ends_with?('.') || text.ends_with?('?') ? text : "#{text}."
        end

        def self.sentence(message : String?, known_names : Set(String)) : String
          text = (message || "no reason was given").strip
          return text if text.empty?
          word = text.split(/\s/, 2).first.sub(/('s|[.,:;!?])+\z/, "")
          if word.matches?(/\A[a-z]+(['-][a-z]+)*\z/) && !known_names.includes?(word)
            text = text[0].upcase + text[1..]
          end
          text.ends_with?('.') || text.ends_with?('?') ? text : "#{text}."
        end

        def self.sentences(messages : Array(String) | Array(String?)) : Hash(String?, String)
          words = messages.compact_map do |message|
            text = (message || "no reason was given").strip
            next if text.empty?
            word = text.split(/\s/, 2).first.sub(/('s|[.,:;!?])+\z/, "")
            word if word.matches?(/\A[a-z]+(['-][a-z]+)*\z/)
          end.uniq
          names = sentence_names(words)
          messages.each_with_object({} of String? => String) { |message, result| result[message] = sentence(message, names) }
        end

        private def self.sentence_names(words : Array(String)) : Set(String)
          return Set(String).new if words.empty?
          placeholders = words.map { "?" }.join(", ")
          Hotdish.db.reader.query_all("SELECT name FROM hosts WHERE name IN (#{placeholders}) UNION SELECT name FROM vms WHERE name IN (#{placeholders})", args: words + words, as: String).to_set
        rescue
          Set(String).new
        end

        def self.capitalize?(text : String) : Bool
          word = text.split(/\s/, 2).first.sub(/('s|[.,:;!?])+\z/, "")
          return false unless word.matches?(/\A[a-z]+(['-][a-z]+)*\z/)
          !known_name?(word)
        end

        def self.known_name?(word : String) : Bool
          !Hotdish.db.reader.query_one?("SELECT 1 FROM hosts WHERE name = ? UNION ALL SELECT 1 FROM vms WHERE name = ? LIMIT 1", word, word, as: Int64).nil?
        rescue
          false
        end

        def self.host_offline?(host_id : Int64) : Bool
          Hotdish.db.reader.query_one?("SELECT status FROM hosts WHERE id = ?", host_id, as: String) == "offline"
        end

        def self.state(vm : Hotdish::VMs::VM, stats : HostTypes::DomainStats?, moving : Bool? = nil) : String
          return vm.status unless vm.ready?
          return "moving" if moving.nil? ? Hotdish::VMs::Moving.active?(vm.id) : moving
          return "host_offline" if host_offline?(vm.host_id)
          live = stats ? stats.state.to_s.underscore : "unknown"
          return "shutting_down" if live == "shutdown" || (live == "running" && vm.desired_state == "stopped")
          live
        end

        def self.host_rows(with_stats : Bool = false) : Array(HostRow)
          rows = Hotdish.db.reader.query_all("SELECT id, name, kind, status, last_seen_at, accepts_new_vms FROM hosts ORDER BY id") do |rs|
            {rs.read(Int64), rs.read(String), rs.read(String), rs.read(String), rs.read(Int64?), rs.read(Int64) != 0}
          end
          rows.map do |(id, name, kind, status, seen, accepts)|
            HostRow.new(id, name, kind, status, seen, with_stats ? Monitoring.latest_host(id) : nil, accepts)
          end
        end

        def self.os_label(image : Hotdish::VMs::Image?) : String
          return "Unknown" unless image
          return "Installed from an ISO" if Hotdish::VMs::GuestOs::ISO_IMAGES.includes?(image.name)
          Hotdish::VMs::Images.label_for(image)
        end

        def self.os_labels : Hash(Int64, String)
          Hotdish::VMs::Images.all.to_h { |image| {image.id, os_label(image)} }
        end

        def self.os_json : Array(NamedTuple(id: String, label: String, family: String, family_label: String, version: String, username: String, arches: Array(String), default: Bool, custom: Bool, behaves_like: String))
          Hotdish::VMs::Systems.offered.map { |choice| os_entry(choice) }
        end

        def self.os_entry(choice : Hotdish::VMs::Systems::Choice) : NamedTuple(id: String, label: String, family: String, family_label: String, version: String, username: String, arches: Array(String), default: Bool, custom: Bool, behaves_like: String)
          version = Hotdish::OsProfiles.find?(choice.id).try(&.version) || ""
          {id: choice.id, label: choice.label, family: choice.group, family_label: choice.group_label, version: version,
           username: choice.username, arches: choice.arches, default: choice.default?, custom: choice.custom?, behaves_like: choice.behaves_like}
        end

        def self.image_note(os_label : String, os_id : String?, host_id : Int64?, host_name : String?, cached : Hash(Int64, Array(String))) : String
          listed = host_id ? cached[host_id]? : nil
          unless host_id && host_name && listed && os_id
            return "The first VM to use #{os_label} on a host waits while that host downloads it."
          end
          return "#{os_label} is already on #{host_name}, so there's no download wait." if listed.includes?(os_id)
          "The first VM using #{os_label} on #{host_name} waits while the host downloads it."
        end

        def self.os_choices(keep : Hotdish::VMs::Image? = nil) : Array(Hotdish::VMs::Systems::Choice)
          offered = Hotdish::VMs::Systems.offered
          return offered unless keep
          id = Hotdish::VMs::Images.os_id_for(keep)
          return offered if offered.any? { |choice| choice.id == id }
          Hotdish::VMs::Systems.find?(id).try { |choice| offered << choice }
          offered
        end

        def self.rows(vms : Array(Hotdish::VMs::VM)) : Array(VmRow)
          hosts = host_rows.to_h { |host| {host.id, host.name} }
          images = Hotdish::VMs::Images.all.to_h { |image| {image.id, image.name} }
          times = Backups::Service.last_and_next_all(vms.map(&.id))
          moving = Hotdish::VMs::Moving.active_ids
          failed = failed_backup_ids(vms.map(&.id))
          waiting = Hotdish::VMs::Pending.waiting_ids
          restarts = Hotdish::VMs::Restarts.all.to_h { |entry| {entry.vm_id, entry.run_at} }
          vms.map do |vm|
            stats = Monitoring.latest_vm(vm.name)
            last, following = times[vm.id]? || {nil.as(Int64?), nil.as(Int64?)}
            VmRow.new(vm, hosts[vm.host_id]? || "unknown", images[vm.image_id]? || "unknown", state(vm, stats, moving.includes?(vm.id)), stats, last, following, failed.includes?(vm.id), vm.ready? && waiting.includes?(vm.id), restarts[vm.id]?)
          end
        end

        def self.failed_backup_ids(vm_ids : Array(Int64)) : Set(Int64)
          found = Set(Int64).new
          return found if vm_ids.empty?
          marks = vm_ids.map { "?" }.join(", ")
          args = vm_ids.map(&.as(DB::Any))
          sql = "SELECT vm_id FROM backups WHERE status = 'failed' AND id IN (SELECT MAX(id) FROM backups WHERE kind != 'database' AND status != 'pruned' AND vm_id IN (#{marks}) GROUP BY vm_id)"
          Hotdish.db.reader.query(sql, args: args) do |rs|
            rs.each { found << rs.read(Int64) }
          end
          found
        end

        def self.json(row : VmRow) : NamedTuple
          vm = row.vm
          stats = row.stats
          data_disks = Hotdish::VMs::Disks.list(vm.id)
          {
            id:              vm.id,
            name:            vm.name,
            uuid:            vm.uuid,
            host_id:         vm.host_id,
            host:            row.host_name,
            image_id:        vm.image_id,
            image:           row.image_name,
            os:              Hotdish::VMs::GuestOs::ISO_IMAGES.includes?(row.image_name) ? "iso" : Hotdish::OsProfiles.id_for_image(row.image_name),
            os_label:        json_os_label(vm, row.image_name),
            iso_install:     Hotdish::VMs::IsoAgent.summary(vm.id),
            script_id:       vm.script_id,
            script_ids:      Hotdish::VMs::Scripts.for_vm(vm.id).map(&.id),
            baseline:        vm.baseline?,
            protected:       vm.protected?,
            status:          row.state == "moving" ? "moving" : vm.status,
            state:           row.state,
            desired_state:   vm.desired_state,
            ip_address:      vm.ip_address,
            ipv6_address:    vm.ipv6_address,
            tailscale_ip:    vm.tailscale_ip,
            vcpus:           vm.vcpus,
            ram_mb:          vm.ram_mb,
            disk_gb:         vm.disk_gb,
            disk_total_gb:   vm.disk_gb + data_disks.sum(0_i64, &.size_gb),
            data_disks:      data_disks.map { |disk| {name: disk.name, size_gb: disk.size_gb, target: disk.target, formatted: disk.formatted, waiting_for_start: disk.pending_start} },
            mac:             vm.mac,
            username:        vm.username,
            notes:           vm.notes,
            created_at:      vm.created_at,
            updated_at:      vm.updated_at,
            cpu_percent:     stats.try(&.cpu_percent),
            memory_used_kb:  stats.try(&.memory_used_kb),
            memory_total_kb: stats.try(&.memory_total_kb),
            last_backup_at:  row.last_backup,
            next_backup_at:  row.next_backup,
            limits:          Hotdish::VMs::Limits.for(vm.id),
            rescue:          rescue_json(vm),
            autostart:       Hotdish.db.reader.query_one?("SELECT autostart FROM vms WHERE id = ?", vm.id, as: Int64) != 0,
            dns:             Hotdish::VMs::VmDns.for(vm.id),
            restart_pending: row.restart_pending,
            restart_at:      row.restart_at,
          }
        end

        def self.json_os_label(vm : Hotdish::VMs::VM, image_name : String) : String
          return "Installed from an ISO" if Hotdish::VMs::GuestOs::ISO_IMAGES.includes?(image_name)
          image = Hotdish::VMs::Images.find?(vm.image_id)
          return Hotdish::VMs::Images.label_for(image) if image && image.custom?
          Hotdish::OsProfiles.for_image?(image_name).try(&.label) || image_name
        end

        def self.rescue_json(vm : Hotdish::VMs::VM) : NamedTuple(phase: String, error: String?, started_at: Int64, started_by: String, disk: String)?
          return nil unless vm.rescue?
          session = Hotdish::VMs::Rescue.find?(vm.id) || return nil
          {phase: session.phase, error: session.error, started_at: session.started_at, started_by: session.started_by, disk: Hotdish::VMs::Rescue::DISK_DEVICE}
        end

        def self.free_addresses(host_id : Int64?, same_vlan : Hotdish::VMs::IpPool::VlanMatch = Hotdish::VMs::IpPool::VlanMatch.any) : {Array(FreeAddress), Bool}
          found = [] of FreeAddress
          truncated = false
          Hotdish::VMs::IpPool.subnets(host_id).group_by(&.host_id).each do |owner, subnets|
            taken = 0
            subnets.each do |subnet|
              next unless same_vlan.allows?(subnet.vlan)
              if taken >= ADDRESS_LIMIT
                truncated = true
                break
              end
              Hotdish::VMs::IpPool.addresses(subnet.id).each do |address|
                next unless address.free?
                if taken >= ADDRESS_LIMIT
                  truncated = true
                  break
                end
                found << FreeAddress.new(address.address, owner, subnet.cidr, subnet.vlan)
                taken += 1
              end
            end
          end
          {found, truncated}
        end

        def self.series(vm : Hotdish::VMs::VM, metrics : Array(String), span : Time::Span) : Array(Float64)
          merged = Hash(Int64, Float64).new(0.0)
          metrics.each do |metric|
            Monitoring.history(vm.host_id, "vm:#{vm.name}", metric, span).each { |(ts, value)| merged[ts] += value }
          end
          merged.keys.sort.map { |ts| merged[ts] }
        end

        def self.sparks(vm : Hotdish::VMs::VM) : Array(Spark)
          hour = 1.hour
          [
            Spark.new("cpu", "CPU", "percent", series(vm, ["cpu"], hour)),
            Spark.new("mem", "Memory", "percent", series(vm, ["mem"], hour)),
            Spark.new("disk", "Disk I/O", "rate", series(vm, ["disk_read", "disk_write"], hour)),
            Spark.new("net", "Network", "rate", series(vm, ["net_rx", "net_tx"], hour)),
          ]
        end

        def self.period_params(range : String, from : Int64? = nil, to : Int64? = nil) : Hash(String, String)
          if range == Hotdish::Monitoring::Period::CUSTOM && from && to
            {"from" => from.to_s, "to" => to.to_s}
          else
            {"range" => range}
          end
        end

        def self.resolve_period(range : String, from : String?, to : String?, now : Int64 = Time.utc.to_unix) : {String, Int64?, Int64?, String?}
          period, error = Hotdish::Monitoring::Period.resolve(range, from, to, now)
          return {period.key, period.from, period.to, nil} if period.custom?
          {period.key, nil, nil, error.try { |message| sentence(message) }}
        end

        def self.chart_url(vm : Hotdish::VMs::VM, metric : String, range : String, from : Int64? = nil, to : Int64? = nil) : String
          query = HTTP::Params.encode({"host_id" => vm.host_id.to_s, "subject" => "vm:#{vm.name}", "metric" => metric}.merge(period_params(range, from, to)))
          "/api/v1/metrics?#{query}"
        end

        def self.charts(vm : Hotdish::VMs::VM, range : String, from : Int64? = nil, to : Int64? = nil) : Array(ChartSpec)
          CHARTS.map do |(title, unit, lines)|
            entries = lines.map { |(label, metric)| {url: chart_url(vm, metric, range, from, to), label: label, metric: metric} }
            capacity, capacity_unit = chart_capacity(lines.first[1], vm.vcpus, "vCPU", vm.ram_mb * 1_048_576_i64)
            ChartSpec.new(title, unit, entries.to_json, capacity: capacity, capacity_unit: capacity_unit)
          end
        end

        def self.chart_capacity(metric : String, cpus : Int32?, cpu_unit : String, memory_bytes : Int64?) : Tuple(Float64?, String)
          case metric
          when "cpu" then cpus && cpus > 0 ? {cpus.to_f, cpu_unit} : {nil, ""}
          when "mem" then memory_bytes && memory_bytes > 0 ? {memory_bytes.to_f, "bytes"} : {nil, ""}
          else            {nil, ""}
          end
        end

        def self.overview_charts(vm : Hotdish::VMs::VM, range : String, from : Int64? = nil, to : Int64? = nil) : Array(ChartSpec)
          OVERVIEW_CHARTS.map do |(title, unit, lines)|
            entries = lines.map { |(label, metric)| {url: chart_url(vm, metric, range, from, to), label: label, metric: metric} }
            ChartSpec.new(title, unit, entries.to_json)
          end
        end

        def self.details_summary(raw : String) : String
          parsed = JSON.parse(raw).as_h?
          return "" unless parsed
          text = parsed.map { |key, value| "#{key}: #{value.as_s? || value.to_s}" }.join(", ")
          text.size > 200 ? "#{text[0, 200]}..." : text
        rescue JSON::ParseException
          ""
        end

        def self.history(vm_name : String, since : Int64) : Array(HistoryRow)
          Hotdish.db.reader.query_all(
            "SELECT ts, actor, action, details, result, source_ip FROM audit_log WHERE (target = ? OR target = ?) AND ts >= ? ORDER BY id DESC LIMIT 100",
            vm_name, "vm:#{vm_name}", since
          ) do |rs|
            HistoryRow.new(rs.read(Int64), rs.read(String), rs.read(String), details_summary(rs.read(String)), rs.read(String), rs.read(String?))
          end
        end

        def self.audit_label(action : String) : String
          parts = action.split('.')
          parts.shift if parts.size > 1 && parts.first == "vm"
          text = parts.join(" ").tr("_", " ")
          text.empty? ? action : text[0].upcase + text[1..]
        end

        def self.activity(history : Array(HistoryRow), jobs : Array(Hotdish::Jobs::Job)) : Array(ActivityRow)
          facts = ActivityText.backup_facts(jobs.select(&.kind.==("backup")).map(&.id))
          rows = jobs.map do |job|
            ActivityRow.new(job.started_at || job.created_at, ActivityText.job_text(job, facts[job.id]?), "", "/jobs/#{job.id}", job.status, job.actor, job.source_ip)
          end
          history.each do |entry|
            next if JOB_AUDITED.includes?(entry.action)
            label = audit_label(entry.action)
            rows << ActivityRow.new(entry.ts, entry.result == "failed" ? "#{label} failed" : label, entry.summary, nil, entry.result, entry.actor, entry.source_ip)
          end
          rows.sort_by { |row| -row.ts }.first(ACTIVITY_LIMIT)
        end

        def self.load_backup_facts(page : VmPage, vm : Hotdish::VMs::VM) : Nil
          page.last_backup = Hotdish::Backups::Store.latest(vm.id)
          page.last_success = Hotdish::Backups::Store.latest_success(vm.id)
          page.backup_schedule = Hotdish::Backups::Schedules.for_vm(vm.id)
          page.next_backup_at = Hotdish::Backups::Service.last_and_next_all([vm.id])[vm.id]?.try(&.[1])
          page.host_neighbours = Hotdish::VMs::Repo.for_host(vm.host_id).count { |other| other.id != vm.id }
          page.last_drill = Hotdish::Backups::Store.last_drill(vm.id)
        end

        EVENTS_SHOWN = 5

        def self.load_overview_extras(page : VmPage, vm : Hotdish::VMs::VM, now : Time = Time.utc) : Nil
          unix = now.to_unix
          month = Hotdish::Monitoring::Bandwidth.month_start(now)
          page.month_out_bytes = Hotdish::Monitoring::Bandwidth.total(vm.host_id, "vm:#{vm.name}", month.to_unix, month.shift(months: 1).to_unix, unix).tx
        end

        def self.console_text(vm : Hotdish::VMs::VM) : String
          host = Hotdish::Hosts.get?(vm.host_id)
          return "" unless host
          host.console_log(vm.name, 16384)
        rescue Hotdish::Host::Error
          ""
        end

        def self.run_summary(result : HostTypes::ExecResult) : String
          output = (result.stdout + result.stderr).strip
          output = "#{output[0, OUTPUT_SNIPPET]}..." if output.size > OUTPUT_SNIPPET
          head = result.timed_out ? "Timed out (exit code #{result.exit_code})." : "Exit code #{result.exit_code}."
          output.empty? ? head : "#{head} #{output}"
        end

        def self.load_snapshots(page : VmPage, vm : Hotdish::VMs::VM) : Nil
          page.snapshot_failure = SnapshotsPresenter.failure(vm.id)
          page.snapshot_schedule = SnapshotsPresenter.schedule_view(vm.id)
          page.snapshots = Hotdish::Snapshots::Service.list(vm)
          page.snapshot_rows = SnapshotsPresenter.rows(page.snapshots, page.active_job, Hotdish::Snapshots::Store.autos(vm.id))
          page.snapshots_frozen = Hotdish::Snapshots::Service.frozen?(vm)
        rescue error : Hotdish::Host::Error | Hotdish::VMs::Error
          page.snapshot_error = sentence(error.message)
        end

        def self.load_features(page : VmPage, vm : Hotdish::VMs::VM) : Nil
          return unless vm.ready?
          host = Hotdish::Hosts.get?(vm.host_id)
          unless host && host.online?
            page.features_error = "#{page.host_name} is offline, so Hot Dish can't read this VM's features right now."
            return
          end
          page.features = Hotdish::VMs::Service.features(vm)
        rescue error : Hotdish::Host::Error | Hotdish::VMs::Error
          page.features_error = sentence(error.message)
        end

        def self.integration_status(row : Hotdish::GuestIntegrations::Row) : {String, String}
          case row.status
          in .installed?      then {"success", "Installed"}
          in .outdated?       then {"warning", "Needs an update"}
          in .not_installed?  then {"secondary", "Not installed"}
          in .not_configured? then {"secondary", "Not set up"}
          in .unavailable?    then {"secondary", "Not available"}
          end
        end

        def self.integration_json(row : Hotdish::GuestIntegrations::Row) : NamedTuple
          {
            id:           row.integration.id,
            title:        row.integration.title,
            status:       row.status.to_s.underscore,
            version:      row.integration.version,
            installed:    row.state.try { |state| {at: state.installed_at, version: state.version} },
            reason:       row.reason,
            settings_url: row.integration.settings_path,
          }
        end

        DATETIME_FORMAT = "%Y-%m-%dT%H:%M"

        def self.default_restart_at(now : Time = Time.local) : Int64
          at = Time.local(now.year, now.month, now.day, 3, 0, 0, location: now.location)
          at += 1.day if at <= now + 30.minutes
          at.to_unix
        end

        def self.datetime_value(unix : Int64) : String
          Time.unix(unix).to_local.to_s(DATETIME_FORMAT)
        end

        def self.parse_datetime(text : String?) : Time
          value = text.try(&.strip).presence || raise Hotdish::VMs::ValidationError.new("pick a date and time")
          Time.parse(value, DATETIME_FORMAT, Time::Location.local)
        rescue Time::Format::Error
          raise Hotdish::VMs::ValidationError.new("#{text} isn't a date and time Hot Dish can read, try something like 2026-12-06T03:00")
        end

        def self.load_pending(page : VmPage, vm : Hotdish::VMs::VM) : Nil
          return unless vm.ready?
          page.restart = Hotdish::VMs::Restarts.find?(vm.id)
          page.pending = Hotdish::VMs::Pending.current(vm)
        end

        def self.load_config(page : VmPage, vm : Hotdish::VMs::VM) : Nil
          return unless vm.ready?
          host = Hotdish::Hosts.get?(vm.host_id)
          unless host && host.online?
            page.config_error = "#{page.host_name} is offline, so Hot Dish can't read this VM's CPU and startup settings right now."
            return
          end
          config = Hotdish::VMs::Service.config(vm)
          page.config = config
          page.pending = Hotdish::VMs::Pending.record(vm, config)
        rescue error : Hotdish::Host::Error | Hotdish::VMs::Error
          page.config_error = sentence(error.message)
        end

        def self.feature_rows(features : HostTypes::VmFeatures) : Array({String, String, Bool})
          [
            {"Give freed disk space back to the host", "When you delete files inside the VM, its weekly fstrim job tells the host and the VM's disk file shrinks.", features.discard},
            {"Random numbers from the host", "Gives the VM a fast source of randomness, so SSH keys and TLS don't stall right after boot.", features.rng},
            {"A fair share of the host's CPU", "When VMs compete for CPU, each one gets time in proportion to its vCPUs, so a 4 vCPU VM gets 4 times what a 1 vCPU VM gets. This one applies right away and follows the vCPU count when you resize.", features.cpu_weight},
            {"Crash recovery", "If the system inside the VM crashes, the host restarts the VM and Hot Dish raises an alert.", features.crash_recovery},
          ]
        end

        def self.load_network(page : VmPage, vm : Hotdish::VMs::VM) : Nil
          page.addresses = Hotdish::VMs::IpPool.addresses_for(vm.id)
          page.vlan = page.addresses.find(&.is_primary).try(&.vlan) || page.addresses.first?.try(&.vlan)
          same_vlan = page.addresses.empty? ? Hotdish::VMs::IpPool::VlanMatch.any : Hotdish::VMs::IpPool::VlanMatch.only(page.vlan)
          page.free_addresses = free_addresses(vm.host_id, same_vlan)[0]
          networks = Hotdish::PrivateNetworks::Repo.for_host(vm.host_id)
          by_id = networks.to_h { |network| {network.id, network} }
          memberships = Hotdish::PrivateNetworks::Repo.memberships(vm.id)
          names = memberships.empty? ? {} of Int64 => String : Hotdish::VMs::Repo.for_host(vm.host_id).to_h { |other| {other.id, other.name} }
          page.private_networks = memberships.map do |member|
            network = by_id[member.network_id]?
            peers = Hotdish::PrivateNetworks::Repo.members(member.network_id).reject { |other| other.vm_id == vm.id }.map do |other|
              PrivatePeer.new(names[other.vm_id]? || "unknown", other.address)
            end
            PrivateMembership.new(member.network_id, network.try(&.name) || "Private network #{member.network_id}", member.address, network.try(&.interface) || "", peers.sort_by(&.name))
          end
          joined = memberships.map(&.network_id).to_set
          page.private_choices = networks.reject { |network| joined.includes?(network.id) }.map do |network|
            PrivateChoice.new(network.id, network.name, network.host_id, network.cidr)
          end
        end

        def self.private_choices(host_id : Int64? = nil) : Array(PrivateChoice)
          networks = host_id ? Hotdish::PrivateNetworks::Repo.for_host(host_id) : Hotdish::PrivateNetworks::Repo.all
          networks.map { |network| PrivateChoice.new(network.id, network.name, network.host_id, network.cidr) }
        end

        def self.load_firewalls(page : VmPage, vm : Hotdish::VMs::VM) : Nil
          page.firewalls = Hotdish::Firewalls::Repo.all
          page.firewall_ids = Hotdish::Firewalls::Repo.for_vm(vm.id).map(&.id)
          page.firewall_rules = (Hotdish::Firewalls::Repo.rules_for(page.firewall_ids) || [] of Hotdish::Firewalls::Rule).uniq { |rule| rule.to_host }
          page.firewall_status, page.firewall_error = Hotdish::Firewalls::Service.status(vm.id)
        end

        def self.page(vm : Hotdish::VMs::VM, tab : String, range : String, month : String? = nil, from : String? = nil, to : String? = nil, section : String? = nil) : VmPage
          section = "setup" if tab == "run" && section.nil?
          tab = VmPage::TAB_ALIASES.fetch(tab, tab)
          tab = "overview" unless tab_keys.includes?(tab)
          range = (Time.utc.to_unix - vm.created_at < 86_400 ? "1h" : OVERVIEW_RANGE) if tab == "overview" && range.empty? && from.nil? && to.nil?
          range, range_from, range_to, range_error = resolve_period(range, from, to)
          page = VmPage.new(vm, tab, range)
          page.state_since = Hotdish::VMs::Repo.state_changed_at(vm.id)
          page.section = settings_section(section)
          page.range_from = range_from
          page.range_to = range_to
          page.range_error = range_error
          page.host_name = host_rows.find { |host| host.id == vm.host_id }.try(&.name) || "unknown"
          page.image_name = os_label(Hotdish::VMs::Images.find?(vm.image_id))
          page.script_names = Hotdish::VMs::Scripts.for_vm(vm.id).map(&.name)
          page.stats = Monitoring.latest_vm(vm.name)
          page.state = state(vm, page.stats)
          page.moving_to = Hotdish::VMs::Moving.target_name(vm.id) if page.state == "moving"
          jobs = Hotdish::Jobs.recent(20, vm.id)
          page.active_job = jobs.find { |job| !job.finished? }
          page.data_disks = Hotdish::VMs::Disks.list(vm.id)
          load_pending(page, vm)
          load_backup_facts(page, vm)
          if vm.rescue?
            page.rescue_session = Hotdish::VMs::Rescue.find?(vm.id)
            page.rescue_password = Hotdish::VMs::Rescue.password(vm.id)
          end
          if vm.failed?
            page.failed_job = jobs.find { |job| job.status == "failed" }
            page.ssh_keys = Hotdish::SSHKeys.all
            page.images = Hotdish::VMs::Images.enabled
            page.saved_scripts = Hotdish::VMs::Scripts.all.reject(&.builtin?)
            page.script_ids = Hotdish::VMs::Scripts.for_vm(vm.id).map(&.id)
          end
          case tab
          when "overview"
            page.charts = overview_charts(vm, range, range_from, range_to)
            page.history = history(vm.name, vm.created_at)
            page.jobs = Hotdish::Jobs.for_vm(vm.id, 20)
            page.activity = activity(page.history, page.jobs)
            page.disk_use = DiskUsePresenter.for(vm, vm.disk_gb + page.data_disk_gb, page.state == "running")
            load_overview_extras(page, vm)
          when "monitoring"
            page.charts = charts(vm, range, range_from, range_to)
            page.bandwidth = BandwidthPresenter.view(vm.host_id, "vm:#{vm.name}", month)
          when "console"
            page.console_text = console_text(vm)
          when "protect"
            page.backups_tab = BackupsPresenter.tab(vm, ADDRESS_LIMIT)
            load_snapshots(page, vm)
          when "network"
            load_network(page, vm)
            page.network_managed = Hotdish::VMs::GuestNetwork.managed?(vm.id)
            load_firewalls(page, vm)
            page.dns_override = Hotdish::VMs::VmDns.for(vm.id)
            page.dns_effective = Hotdish::VMs::VmDns.effective(page.addresses, page.dns_override)
          when "settings"
            case page.section
            when "access"
              page.ssh_keys = Hotdish::SSHKeys.all
            when "setup"
              page.saved_scripts = Hotdish::VMs::Scripts.all
              load_features(page, vm)
              load_config(page, vm)
              page.integrations = Hotdish::GuestIntegrations.rows(vm)
            when "manage"
              page.ssh_keys = Hotdish::SSHKeys.all
              page.images = Hotdish::VMs::Images.enabled
              page.saved_scripts = Hotdish::VMs::Scripts.all.reject(&.builtin?)
              page.script_ids = Hotdish::VMs::Scripts.for_vm(vm.id).map(&.id)
            end
          end
          page
        end
      end
    end
  end
end
