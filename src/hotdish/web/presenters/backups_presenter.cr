require "json"
require "uri"
require "set"
require "../../backups/service"
require "../../backups/retention"
require "../../vms/move"
require "../../jobs/runner"
require "../helpers"
require "./snapshots_presenter"

module Hotdish
  module Web
    module Presenters
      module BackupsPresenter
        extend Helpers

        alias BK = ::Hotdish::Backups

        NAME_LIMIT      = ::Hotdish::VMs::Names::LIMIT
        RESTORE_SUFFIX  = "-restored"
        RECENT_LIMIT    =  20
        ADDRESS_LIMIT   = 512
        SHOWS           = {"all", "backups", "snapshots"}
        RATE_SAMPLES    = 10
        MEASURED_SPREAD = {0.8, 1.5}
        ASSUMED_SPREAD  = {0.5, 1.5}

        record Readiness, s3 : Bool, s3_unreadable : Bool, key : Bool, host_id : Int64? = nil do
          def ready? : Bool
            s3 && key
          end
        end

        record ChainInfo, full : Bool, earlier : Int32, restore_bytes : Int64, dependents : Int32, broken : Bool, base_at : Int64? do
          def needs_others? : Bool
            !full && earlier > 0
          end

          def base_date : String
            base_at.try { |stamp| Time.unix(stamp).to_local.to_s("%b %-d") } || "earlier"
          end
        end

        record HostRate, per_second : Float64?, samples : Int32 do
          def measured? : Bool
            !per_second.nil?
          end
        end

        record Estimate, low : Int64, high : Int64, samples : Int32 do
          def measured? : Bool
            samples > 0
          end

          def text : String
            return "about 1 min" if high <= 60
            low_min = {low // 60, 1_i64}.max
            high_min = (high + 59) // 60
            if high_min >= 120
              low_h = {(low / 3600.0).round.to_i, 1}.max
              high_h = {(high / 3600.0).round.to_i, low_h}.max
              return low_h == high_h ? "about #{low_h} h" : "about #{low_h} to #{high_h} h"
            end
            low_min >= high_min ? "about #{high_min} min" : "about #{low_min} to #{high_min} min"
          end
        end

        record Item, backup : BK::Backup?, job : ::Hotdish::Jobs::Job?, chain : ChainInfo? = nil do
          def full : Bool
            backup.try(&.full?) || false
          end

          def bytes : Int64
            backup.try(&.total_bytes) || 0_i64
          end

          def running? : Bool
            if stored = backup
              return stored.running?
            end
            job.try { |active| !active.finished? } || false
          end

          def taken_at : Int64
            backup.try(&.started_at) || job.try { |active| active.started_at || active.created_at } || 0_i64
          end

          def how : String
            kind = backup.try(&.kind) || job.try { |active| BackupsPresenter.job_kind(active) } || "scheduled"
            kind == "manual" ? "Manual" : "Scheduled"
          end

          def status : String
            return "running" if running?
            backup.try(&.status) || "running"
          end

          def percent : Float64?
            job.try(&.percent)
          end

          def phase : String
            job.try(&.phase) || "starting"
          end

          def restorable? : Bool
            return false unless backup.try(&.restorable?)
            !chain.try(&.broken)
          end

          def deletable? : Bool
            (chain.try(&.dependents) || 0) == 0
          end

          def manifest? : Bool
            !backup.try(&.manifest).nil?
          end
        end

        record Tab,
          vm : ::Hotdish::VMs::VM,
          readiness : Readiness,
          items : Array(Item),
          schedule : BK::Schedule,
          next_at : Int64?,
          last_drill : BK::Drill?,
          hosts : Array(HostChoice),
          host_id : Int64,
          free_addresses : Array(FreeIp),
          ip_truncated : Bool,
          restore_name : String,
          stored_bytes : Int64? = nil,
          rates : Hash(Int64, HostRate) = {} of Int64 => HostRate do
          def busy? : Bool
            items.any?(&.running?)
          end

          def empty? : Bool
            items.empty?
          end

          def available_hosts : Array(HostChoice)
            hosts.select(&.available?)
          end

          def can_restore? : Bool
            !available_hosts.empty? && !free_addresses.empty?
          end

          def succeeded_count : Int32
            items.count { |item| item.backup.try(&.succeeded?) || false }
          end

          def buckets : Hash(Int64, Array(String))
            entries = items.compact_map(&.backup).select(&.succeeded?).map { |backup| BK::Retention::Entry.new(backup.id, backup.started_time, backup.size_bytes || 0_i64, backup.parent_id) }
            BK::Retention.buckets(entries, schedule.keep_daily, schedule.keep_weekly, Time::Location.local, schedule.keep_monthly)
          end

          def item_for(backup_id : Int64?) : Item?
            return unless backup_id
            items.find { |item| item.backup.try(&.id) == backup_id }
          end

          def default_restore_item : Item?
            items.find(&.restorable?)
          end

          def target(item : Item, now : Time = Time.local) : RestoreTarget?
            backup = item.backup || return
            BackupsPresenter.restore_target(backup, item.chain, hosts, rates, now)
          end

          def panel(item : Item, open : Bool, now : Time = Time.local) : RestorePanel?
            chosen = target(item, now) || return
            RestorePanel.new(chosen, vm, readiness, hosts, free_addresses, ip_truncated, restore_name, BackupsPresenter.vm_tab_path(vm.name), open)
          end
        end

        record HostChoice, id : Int64, name : String, reason : String? = nil do
          def available? : Bool
            reason.nil?
          end
        end

        record RestoreTarget, backup : BK::Backup, chain : ChainInfo?, when_label : String, age : String, bytes : Int64, host_id : Int64, estimates : Hash(Int64, String)

        record RestorePanel,
          target : RestoreTarget,
          vm : ::Hotdish::VMs::VM?,
          readiness : Readiness,
          hosts : Array(HostChoice),
          free_addresses : Array(FreeIp),
          ip_truncated : Bool,
          restore_name : String,
          return_to : String,
          open : Bool do
          def ready? : Bool
            readiness.ready?
          end

          def available_hosts : Array(HostChoice)
            hosts.select(&.available?)
          end

          def can_new? : Bool
            !available_hosts.empty? && !free_addresses.empty?
          end

          def vm_name : String
            target.backup.vm_name
          end
        end

        record RestorePoint, position : Int32, at : Int64, backup : Item?, snapshot : SnapshotsPresenter::Row? do
          def backup? : Bool
            !backup.nil?
          end

          def kind : String
            backup? ? "backup" : "snapshot"
          end

          def kind_label : String
            backup? ? "Backup" : "Snapshot"
          end

          def backup_id : Int64?
            backup.try(&.backup).try(&.id)
          end

          def dom_id : String
            if id = backup_id
              "restore_point_backup_#{id}"
            elsif row = snapshot
              "restore_point_snapshot_#{row.name}"
            else
              "restore_point_#{position}"
            end
          end
        end

        record RestoreDay, key : String, label : String, points : Array(RestorePoint)

        record Listing, days : Array(RestoreDay), show : String, visible : Set(Int32), older : Int32, expanded : Bool, backups : Int32, snapshots : Int32 do
          def visible?(point : RestorePoint) : Bool
            visible.includes?(point.position)
          end

          def day_visible?(day : RestoreDay) : Bool
            day.points.any? { |point| visible?(point) }
          end

          def empty? : Bool
            backups + snapshots == 0
          end

          def path(base : String, show : String? = nil, restore : Int64? = nil, expanded : Bool? = nil) : String
            chosen = show || self.show
            params = [] of String
            params << "show=#{chosen}" unless chosen == "all"
            params << "restore=#{restore}" if restore
            params << "older=1" if expanded.nil? ? self.expanded : expanded
            params.empty? ? base : "#{base}?#{params.join("&")}"
          end
        end

        record DeletedGroup, vm_name : String, items : Array(Item), bytes : Int64, newest_at : Int64, restore_id : Int64? do
          def count : Int32
            items.size
          end
        end

        record FreeIp, address : String, host_id : Int64, subnet : String, vlan : Int32? = nil do
          def label : String
            vlan.try { |tag| "#{address} (#{subnet}, VLAN #{tag})" } || "#{address} (#{subnet})"
          end
        end

        record IndexRow,
          vm : ::Hotdish::VMs::VM,
          schedule : BK::Schedule,
          last : BK::Backup?,
          next_at : Int64?,
          drill : BK::Drill?,
          job : ::Hotdish::Jobs::Job?,
          ready : Bool

        record Totals, bytes : Int64, count : Int64, destination : String?

        def self.tab(vm : ::Hotdish::VMs::VM, address_limit : Int32) : Tab
          _, next_at = BK::Service.last_and_next(vm.id)
          hosts = restore_hosts
          available = hosts.select(&.available?)
          addresses, truncated = free_addresses(available.map(&.id), address_limit)
          rates = available.to_h { |host| {host.id, host_rate(host.id)} }
          Tab.new(
            vm, readiness(vm.host_id), items(vm.id), BK::Schedules.for_vm(vm.id), next_at,
            BK::Store.last_drill(vm.id), hosts, vm.host_id, addresses, truncated, restore_name(vm.name), BK::Store.stored_bytes(vm.id), rates
          )
        end

        def self.restore_hosts : Array(HostChoice)
          closed = ::Hotdish::VMs::Intake.closed_ids
          ::Hotdish::Hosts.all.sort_by(&.id).map do |host|
            reason = if !host.online?
                       "offline"
                     elsif closed.includes?(host.id)
                       "closed to new VMs"
                     end
            HostChoice.new(host.id, host.name, reason)
          end
        end

        def self.free_addresses(host_ids : Array(Int64), limit : Int32) : {Array(FreeIp), Bool}
          found = [] of FreeIp
          return {found, false} if host_ids.empty?
          marks = host_ids.map { "?" }.join(", ")
          args = host_ids.map(&.as(DB::Any)) << (limit + 1).to_i64
          truncated = false
          Hotdish.db.reader.query(<<-SQL, args: args) do |rs|
            SELECT address, host_id, cidr, vlan, rank FROM (
              SELECT i.address, s.host_id, s.cidr, s.vlan, ROW_NUMBER() OVER (PARTITION BY s.host_id ORDER BY s.id, i.position) AS rank
              FROM ips i JOIN subnets s ON s.id = i.subnet_id
              WHERE i.state = 'free' AND s.host_id IN (#{marks})
            ) WHERE rank <= ? ORDER BY host_id, rank
            SQL
            rs.each do
              address, host_id, cidr, vlan, rank = rs.read(String), rs.read(Int64), rs.read(String), rs.read(Int64?), rs.read(Int64)
              if rank > limit
                truncated = true
                next
              end
              found << FreeIp.new(address, host_id, cidr, vlan.try(&.to_i32))
            end
          end
          {found, truncated}
        end

        def self.readiness(host_id : Int64? = nil) : Readiness
          s3, unreadable = begin
            {host_id ? BK::S3Targets.configured?(host_id) : !::Hotdish::S3.target?.nil?, false}
          rescue BK::Unavailable
            {false, true}
          end
          Readiness.new(s3, unreadable, key_present?, host_id)
        end

        def self.key_present? : Bool
          File.exists?(::Hotdish::Keys.age_identity_path)
        end

        def self.items(vm_id : Int64) : Array(Item)
          active = ::Hotdish::Jobs.recent(20, vm_id).select { |job| job.kind == "backup" && !job.finished? }
          backups = BK::Service.list(vm_id)
          linked = backups.compact_map(&.job_id).to_set
          pending = active.reject { |job| linked.includes?(job.id) }.map { |job| Item.new(nil, job) }
          chains = chain_infos(backups)
          pending + backups.map { |backup| Item.new(backup, backup.job_id.try { |id| active.find { |job| job.id == id } }, chains[backup.id]?) }
        end

        def self.chain_infos(backups : Array(BK::Backup)) : Hash(Int64, ChainInfo)
          by_id = backups.to_h { |backup| {backup.id, backup} }
          dependents = Hash(Int64, Int32).new(0)
          backups.each do |backup|
            next unless backup.status.in?("succeeded", "running")
            backup.parent_id.try { |id| dependents[id] += 1 }
          end
          infos = {} of Int64 => ChainInfo
          backups.each do |backup|
            next unless backup.succeeded?
            if backup.full?
              infos[backup.id] = ChainInfo.new(true, 0, backup.total_bytes, dependents[backup.id], false, nil)
              next
            end
            members = walk(backup, by_id)
            if members
              earlier = members[0...-1]
              total = members.sum(0_i64, &.total_bytes)
              infos[backup.id] = ChainInfo.new(false, earlier.size, total, dependents[backup.id], false, members.first.started_at)
            else
              infos[backup.id] = ChainInfo.new(false, 0, backup.total_bytes, dependents[backup.id], true, nil)
            end
          end
          infos
        end

        private def self.walk(backup : BK::Backup, by_id : Hash(Int64, BK::Backup)) : Array(BK::Backup)?
          members = [backup]
          current = backup
          while current.incremental
            parent_id = current.parent_id || return nil
            return nil if members.size > BK::Chain::MAX_PIECES * 2
            parent = by_id[parent_id]? || BK::Store.backup(parent_id) || return nil
            return nil unless parent.succeeded?
            members.unshift(parent)
            current = parent
          end
          members
        end

        def self.host_rate(host_id : Int64) : HostRate
          rates = [] of Float64
          Hotdish.db.reader.query(
            "SELECT bytes_total, started_at, finished_at FROM jobs WHERE host_id = ? AND kind IN ('restore', 'drill') AND status = 'succeeded' AND bytes_total > 0 AND started_at IS NOT NULL AND finished_at IS NOT NULL AND finished_at >= started_at ORDER BY finished_at DESC, id DESC LIMIT ?",
            host_id, RATE_SAMPLES.to_i64
          ) do |rs|
            rs.each do
              total, started, finished = rs.read(Int64), rs.read(Int64), rs.read(Int64)
              rates << total.to_f / {finished - started, 1_i64}.max
            end
          end
          return HostRate.new(nil, 0) if rates.empty?
          HostRate.new(median(rates), rates.size)
        end

        def self.median(values : Array(Float64)) : Float64
          sorted = values.sort
          middle = sorted.size // 2
          sorted.size.odd? ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2
        end

        def self.estimate(bytes : Int64, rate : HostRate) : Estimate
          spread = rate.measured? ? MEASURED_SPREAD : ASSUMED_SPREAD
          per_second = rate.per_second || ::Hotdish::VMs::Move::ASSUMED_RATE.to_f
          seconds = bytes / {per_second, 1.0}.max
          Estimate.new((seconds * spread[0]).round.to_i64, (seconds * spread[1]).round.to_i64, rate.samples)
        end

        def self.restore_estimate(host_id : Int64, bytes : Int64) : Estimate
          estimate(bytes, host_rate(host_id))
        end

        def self.estimate_sentence(bytes : Int64, host_name : String, estimate : Estimate) : String
          basis = if estimate.measured?
                    "Based on the last #{estimate.samples == 1 ? "restore" : "#{estimate.samples} restores"} on it."
                  else
                    "That's a guess, since no restore has been timed on it yet."
                  end
          "Downloads #{bytes(bytes)} and rebuilds the disk, #{estimate.text} on #{host_name}. #{basis}"
        end

        def self.age_text(seconds : Int) : String
          total = {seconds.to_i64, 0_i64}.max
          return "under a minute" if total < 60
          return "#{total // 60} min" if total < 3600
          if total < 86_400
            hours, minutes = total // 3600, (total % 3600) // 60
            return minutes.zero? ? "#{hours} h" : "#{hours} h #{minutes} min"
          end
          days, hours = total // 86_400, (total % 86_400) // 3600
          hours.zero? ? "#{days} d" : "#{days} d #{hours} h"
        end

        def self.day_label(at : Int64, now : Time = Time.local, location : Time::Location = Time::Location.local) : String
          moment = Time.unix(at).in(location)
          today = now.in(location)
          return "Today" if moment.to_s("%Y-%m-%d") == today.to_s("%Y-%m-%d")
          return "Yesterday" if moment.to_s("%Y-%m-%d") == today.shift(days: -1).to_s("%Y-%m-%d")
          moment.year == today.year ? moment.to_s("%b %-d") : moment.to_s("%b %-d, %Y")
        end

        def self.when_label(at : Int64, now : Time = Time.local, location : Time::Location = Time::Location.local) : String
          day = day_label(at, now, location)
          day = day.downcase if day.in?("Today", "Yesterday")
          "#{day} #{Time.unix(at).in(location).to_s("%H:%M")}"
        end

        def self.time_label(at : Int64, location : Time::Location = Time::Location.local) : String
          Time.unix(at).in(location).to_s("%H:%M")
        end

        RETRY_WINDOW = 6_i64 * 3600
        TRIES        = {2 => "second", 3 => "third", 4 => "fourth"}

        def self.retry_notes(items : Array(Item), location : Time::Location = Time::Location.local) : {Hash(Int64, String), Set(Int64)}
          notes = {} of Int64 => String
          hidden = Set(Int64).new
          failures = [] of BK::Backup
          items.compact_map(&.backup).select(&.kind.==("scheduled")).sort_by { |backup| {backup.started_at, backup.id} }.each do |backup|
            failures.clear if (first = failures.first?) && backup.started_at - first.started_at > RETRY_WINDOW
            if backup.status == "failed"
              failures << backup
            elsif backup.succeeded? && (first = failures.first?)
              reason = first.error.to_s.downcase.matches?(/timed out|timeout/) ? "timed out" : "failed"
              notes[backup.id] = "#{TRIES[failures.size + 1]? || "another"} try, the #{time_label(first.started_at, location)} run #{reason}"
              failures.each { |failed| hidden << failed.id }
              failures.clear
            else
              failures.clear
            end
          end
          {notes, hidden}
        end

        def self.default_host(hosts : Array(HostChoice), *preferred : Int64?) : Int64
          available = hosts.select(&.available?)
          preferred.each do |wanted|
            next unless wanted
            return wanted if available.any? { |choice| choice.id == wanted }
          end
          available.first?.try(&.id) || preferred.to_a.compact.first? || 0_i64
        end

        def self.restore_target(backup : BK::Backup, chain : ChainInfo?, hosts : Array(HostChoice), rates : Hash(Int64, HostRate), now : Time = Time.local, fallback_host : Int64? = nil) : RestoreTarget
          bytes = chain.try(&.restore_bytes) || backup.total_bytes
          estimates = hosts.select(&.available?).to_h do |choice|
            {choice.id, estimate_sentence(bytes, choice.name, estimate(bytes, rates[choice.id]? || HostRate.new(nil, 0)))}
          end
          RestoreTarget.new(backup, chain, when_label(backup.started_at, now), age_text(now.to_unix - backup.started_at), bytes, default_host(hosts, backup.host_id, fallback_host), estimates)
        end

        def self.show_filter(raw : String?) : String
          value = raw.try(&.strip.downcase) || "all"
          SHOWS.includes?(value) ? value : "all"
        end

        def self.restore_points(items : Array(Item), rows : Array(SnapshotsPresenter::Row)) : Array(RestorePoint)
          raw = [] of {Int64, Int32, Item?, SnapshotsPresenter::Row?}
          items.each { |item| raw << {item.taken_at, 0, item, nil} }
          rows.each { |row| raw << {row.snapshot.try(&.created_at) || row.busy.try(&.created_at) || 0_i64, 1, nil, row} }
          ordered = raw.each_with_index.to_a.sort_by { |pair| {-pair[0][0], pair[0][1], pair[1]} }
          ordered.map_with_index { |pair, position| RestorePoint.new(position, pair[0][0], pair[0][2], pair[0][3]) }
        end

        def self.listing(items : Array(Item), rows : Array(SnapshotsPresenter::Row), show : String? = nil, expanded : Bool = false, now : Time = Time.local, location : Time::Location = Time::Location.local, limit : Int32 = RECENT_LIMIT) : Listing
          chosen = show_filter(show)
          points = restore_points(items, rows)
          matching = points.select { |point| chosen == "all" || (chosen == "backups") == point.backup? }
          shown = expanded ? matching : matching.first(limit)
          days = [] of RestoreDay
          points.each do |point|
            key = Time.unix(point.at).in(location).to_s("%Y-%m-%d")
            if (last = days.last?) && last.key == key
              last.points << point
            else
              days << RestoreDay.new(key, day_label(point.at, now, location), [point])
            end
          end
          Listing.new(days, chosen, shown.map(&.position).to_set, matching.size - shown.size, expanded, points.count(&.backup?), points.count { |point| !point.backup? })
        end

        def self.keep_note(item : Item, buckets : Hash(Int64, Array(String)), schedule : BK::Schedule, now : Time = Time.local, location : Time::Location = Time::Location.local) : String?
          backup = item.backup || return
          return unless backup.succeeded?
          names = buckets[backup.id]?
          unless names
            return "kept because later backups build on it" if (item.chain.try(&.dependents) || 0) > 0
            return
          end
          start = Time.unix(backup.started_at).in(location)
          today = now.in(location)
          monthly = names.includes?("monthly") && start.to_s("%Y-%m") != today.to_s("%Y-%m")
          weekly = names.includes?("weekly") && start.calendar_week != today.calendar_week
          return unless monthly || weekly
          ends = [] of Time
          ends << start.shift(days: schedule.keep_daily) if names.includes?("daily")
          ends << start.shift(weeks: schedule.keep_weekly) if weekly
          ends << start.shift(months: schedule.keep_monthly) if monthly
          last = ends.max
          if days = schedule.max_age_days
            cap = start.shift(days: days)
            last = cap if cap < last
          end
          stamp = last.year == today.year ? last.to_s("%b %-d") : last.to_s("%b %-d, %Y")
          "#{monthly ? "monthly" : "weekly"}, kept until #{stamp}"
        end

        def self.keeping_text(schedule : BK::Schedule) : String
          parts = [] of String
          parts << "#{schedule.keep_daily} daily" if schedule.keep_daily > 0
          parts << "#{schedule.keep_weekly} weekly" if schedule.keep_weekly > 0
          parts << "#{schedule.keep_monthly} monthly" if schedule.keep_monthly > 0
          text = parts.empty? ? "Newest only" : parts.join(", ")
          if days = schedule.max_age_days
            text += ", nothing older than #{days == 1 ? "1 day" : "#{days} days"}"
          end
          text
        end

        def self.timing_short(schedule : BK::Schedule) : String
          timing_text(schedule).chomp('.')
        end

        def self.drill_summary(drill : BK::Drill?) : {String, String}
          return {"secondary", "Never"} unless drill
          day = Time.unix(drill.started_at).to_local.to_s("%b %-d")
          case drill.status
          when "succeeded"
            took = drill.duration_ms.try { |millis| ", booted in #{duration(millis // 1000)}" } || ""
            {"success", "#{day}#{took}"}
          when "running"
            {"warning", "Running now"}
          when "failed"
            {"danger", "#{day}, failed"}
          else
            {"secondary", "#{day}, #{drill.status.tr("_", " ")}"}
          end
        end

        def self.snapshot_text(row : SnapshotsPresenter::Row, taker : String? = nil, host : String? = nil) : {String, String}
          snapshot = row.snapshot
          description = snapshot.try(&.description).presence || row.busy.try(&.description).presence
          who = if row.automatic
                  "automatic"
                elsif taker && taker != "system"
                  "by #{taker}"
                else
                  "by hand"
                end
          size = snapshot && snapshot.disk_bytes > 0 ? bytes(snapshot.disk_bytes) : nil
          place = [size, host.try { |name| "on #{name}" }].compact.join(" ")
          detail = place.empty? ? who : "#{who}, #{place}"
          {description || row.name, detail}
        end

        def self.deleted_groups : Array(DeletedGroup)
          backups = Hotdish.db.reader.query_all(
            "SELECT #{BK::Backup::COLUMNS} FROM backups WHERE vm_id IS NULL AND kind != 'database' AND status = 'succeeded' ORDER BY started_at DESC, id DESC"
          ) { |rs| BK::Backup.from_rs(rs) }
          chains = chain_infos(backups)
          groups = backups.group_by(&.vm_name).map do |name, group|
            items = group.map { |backup| Item.new(backup, nil, chains[backup.id]?) }
            DeletedGroup.new(name, items, group.sum(0_i64, &.total_bytes), group.first.started_at, items.find(&.restorable?).try(&.backup).try(&.id))
          end
          groups.sort_by { |group| {-group.newest_at, group.vm_name} }
        end

        def self.panel_for(backup : BK::Backup, now : Time = Time.local) : RestorePanel
          chain = chain_infos([backup])[backup.id]?
          hosts = restore_hosts
          available = hosts.select(&.available?)
          addresses, truncated = free_addresses(available.map(&.id), ADDRESS_LIMIT)
          rates = available.to_h { |host| {host.id, host_rate(host.id)} }
          target = restore_target(backup, chain, hosts, rates, now)
          RestorePanel.new(target, nil, readiness(backup.host_id), hosts, addresses, truncated, restore_name(backup.vm_name), "/backups", true)
        end

        def self.job_kind(job : ::Hotdish::Jobs::Job) : String?
          JSON.parse(job.params)["kind"]?.try(&.as_s?)
        rescue JSON::ParseException
          nil
        end

        def self.restore_name(vm_name : String) : String
          base = vm_name.matches?(/\A[a-z]/) ? vm_name : "vm-#{vm_name}"
          base = base[0, NAME_LIMIT - RESTORE_SUFFIX.size - 3].rstrip('-')
          candidate = "#{base}#{RESTORE_SUFFIX}"
          (2..99).each do |number|
            break unless name_taken?(candidate)
            candidate = "#{base}#{RESTORE_SUFFIX}-#{number}"
          end
          candidate
        end

        def self.name_taken?(name : String) : Bool
          !Hotdish.db.reader.query_one?("SELECT 1 FROM vms WHERE name = ?", name, as: Int32).nil?
        end

        def self.index_rows : Array(IndexRow)
          vms = ::Hotdish::VMs::Repo.all
          times = BK::Service.last_and_next_all(vms.map(&.id))
          ready = {} of Int64 => Bool
          vms.map do |machine|
            _, next_at = times[machine.id]? || {nil, nil}
            job = ::Hotdish::Jobs.recent(20, machine.id).find { |candidate| candidate.kind == "backup" && !candidate.finished? }
            host_ready = ready.fetch(machine.host_id) { ready[machine.host_id] = readiness(machine.host_id).ready? }
            IndexRow.new(machine, BK::Schedules.for_vm(machine.id), BK::Store.latest(machine.id), next_at, BK::Store.last_drill(machine.id), job, host_ready)
          end
        end

        def self.totals : Totals
          bytes, count = Hotdish.db.reader.query_one(
            "SELECT COALESCE(SUM(#{Backups::Backup::TOTAL_BYTES_SQL}), 0), COUNT(*) FROM backups WHERE kind != 'database' AND status = 'succeeded'",
            as: {Int64, Int64}
          )
          Totals.new(bytes, count, destination)
        end

        def self.destination : String?
          target = ::Hotdish::S3.target? || return
          place = "s3://#{target.bucket}/#{target.prefix}"
          endpoint = target.endpoint.sub(/\Ahttps?:\/\//, "")
          endpoint.empty? ? place : "#{place} on #{endpoint}"
        end

        def self.timing_text(schedule : BK::Schedule) : String
          return "Scheduled backups are off." if schedule.off?
          hour = "#{schedule.hour.to_s.rjust(2, '0')}:00"
          schedule.weekly? ? "Every #{BK::Schedule::WEEKDAYS[schedule.weekday]} at #{hour}." : "Every day at #{hour}."
        end

        def self.retention_text(schedule : BK::Schedule) : String
          spans = [] of String
          spans << count_text(schedule.keep_daily, "day")
          spans << count_text(schedule.keep_weekly, "week") if schedule.keep_weekly > 0
          spans << count_text(schedule.keep_monthly, "month") if schedule.keep_monthly > 0
          joined = spans.size == 1 ? spans.first : "#{spans[0...-1].join(", ")} and #{spans.last}"
          text = "Keeps the newest backup, plus the newest from each of the last #{joined} that have one."
          if days = schedule.max_age_days
            text += " Anything older than #{days == 1 ? "1 day" : "#{days} days"} is deleted, except the newest."
          end
          text
        end

        def self.count_text(count : Int32, unit : String) : String
          count == 1 ? "1 #{unit}" : "#{count} #{unit}s"
        end

        def self.size_text(schedule : BK::Schedule, stored : Int64? = nil) : String
          now = stored ? " Using #{BK::ScheduleDefaults.gb_text(stored)} now." : ""
          limit = schedule.max_bytes
          return "No space limit.#{now}" unless limit
          "Capped at #{BK::ScheduleDefaults.gb_text(limit)} in S3.#{now}"
        end

        record Group, key : String, label : String, text : String, uses_defaults : Bool

        def self.schedule_groups(schedule : BK::Schedule, stored : Int64? = nil) : Array(Group)
          [
            Group.new("timing", "When", timing_text(schedule), schedule.uses_defaults?("timing")),
            Group.new("retention", "What to keep", retention_text(schedule), schedule.uses_defaults?("retention")),
            Group.new("size_limit", "Space limit", size_text(schedule, stored), schedule.uses_defaults?("size_limit")),
            Group.new("full_every", "Full copies", full_every_text(schedule), schedule.uses_defaults?("full_every")),
            Group.new("copy", "Upload", copy_text(schedule), schedule.uses_defaults?("copy")),
          ]
        end

        def self.needs_text(chain : ChainInfo) : String
          base = chain.base_at.try { |at| Time.unix(at).to_local.to_s("%b %-d, %Y %H:%M") } || "earlier"
          return "Builds on the full backup from #{base}." if chain.earlier <= 1
          between = chain.earlier - 1
          "Builds on the full backup from #{base} and the #{between == 1 ? "backup" : "#{between} backups"} after it."
        end

        def self.full_every_text(schedule : BK::Schedule) : String
          days = schedule.full_every
          return "Every backup is a full copy." if days <= 0
          every = days == 1 ? "every day" : "every #{days} days"
          "A full copy #{every}, with changes only in between."
        end

        def self.copy_text(schedule : BK::Schedule) : String
          schedule.stream? ? "Streams straight to S3." : "Copies on the host first, then uploads to S3."
        end

        def self.drill_text(schedule : BK::Schedule) : String
          return "Restore drills are off." unless schedule.drills_enabled?
          every = schedule.drill_interval_days == 1 ? "every day" : "every #{schedule.drill_interval_days} days"
          "Restore drills run #{every}."
        end

        def self.sentence(message : String?, fallback : String) : String
          text = (message || "").strip
          text = fallback if text.empty?
          text = text[0].upcase + text[1..]
          text.ends_with?('.') ? text : "#{text}."
        end

        def self.vm_tab_path(name : String) : String
          "/vms/#{URI.encode_path_segment(name)}/protect"
        end

        def self.schedule_anchor(name : String) : String
          "#{vm_tab_path(name)}#schedule"
        end

        def self.schedule_path(name : String) : String
          "/backups/vms/#{URI.encode_path_segment(name)}"
        end

        def self.in_use?(backup_id : Int64) : Bool
          jobs = Hotdish.db.reader.query_one(
            "SELECT COUNT(*) FROM jobs WHERE kind IN ('restore', 'backup_delete') AND status IN ('queued', 'waiting', 'running') AND json_extract(params, '$.backup_id') = ?",
            backup_id.to_s, as: Int64
          )
          drills = Hotdish.db.reader.query_one("SELECT COUNT(*) FROM drills WHERE backup_id = ? AND status = 'running'", backup_id, as: Int64)
          jobs + drills > 0
        end
      end
    end
  end
end
