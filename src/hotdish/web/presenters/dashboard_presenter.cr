require "./records"
require "./vm_presenter"
require "./host_presenter"
require "./backups_presenter"
require "./capacity_presenter"
require "./setup_steps"
require "./job_text"
require "./activity_text"
require "./host_inventory"

module Hotdish
  module Web
    module Presenters
      module DashboardPresenter
        record Attention, kind : String, title : String, detail : String, href : String, action : String
        record Allocated, vcpus : Int64, ram_mb : Int64
        record ActivityLine, text : String, failed : Bool
        record BackupBatch, count : Int32, done : Int32, failed : Int32, running : Int32, sent_bytes : Int64
        record ActivityEntry, at : Int64, job : Hotdish::Jobs::Job, batch : BackupBatch? = nil

        RANK            = {"danger" => 0, "warning" => 1, "secondary" => 2}
        ATTENTION_SHOWN =    5
        ERROR_LIMIT     =  160
        HIGH_USAGE      = 70.0
        FULL_USAGE      = 90.0
        RECENT_ACTIVITY =   12
        ACTIVITY_SCAN   =  300
        BATCH_WINDOW    =  120
        BUSIEST         =    5

        def self.alerts : Array(AlertRow)
          Monitoring::Alerts.firing.map do |alert|
            AlertRow.new(alert.id, alert.rule_key, alert.subject, alert.message, alert.started_at, alert.acknowledged?)
          end
        end

        def self.bar_class(percent : Float64?) : String
          return "progress-bar" unless percent
          return "progress-bar bg-danger" if percent >= FULL_USAGE
          return "progress-bar bg-warning" if percent >= HIGH_USAGE
          "progress-bar"
        end

        def self.busiest(rows : Array(VmRow), limit : Int32 = BUSIEST) : Array(VmRow)
          rows.sort_by { |row| {-(row.stats.try(&.cpu_percent) || -1.0), row.vm.name} }.first(limit)
        end

        def self.day_label(day : String, today : Time = Time.local) : String
          return "Today" if day == today.to_s("%Y-%m-%d")
          return "Yesterday" if day == (today - 1.day).to_s("%Y-%m-%d")
          Time.parse(day, "%Y-%m-%d", Time::Location.local).to_s("%b %-d")
        end

        def self.allocated : Hash(Int64, Allocated)
          found = {} of Int64 => Allocated
          Hotdish.db.reader.query_each("SELECT host_id, COALESCE(SUM(vcpus), 0), COALESCE(SUM(ram_mb), 0) FROM vms GROUP BY host_id") do |rs|
            found[rs.read(Int64)] = Allocated.new(rs.read(Int64), rs.read(Int64))
          end
          found
        end

        def self.attention(hosts : Array(Presenters::HostInventory::Row), alerts : Array(AlertRow), vms : Array(VmRow), rooms : Hash(Int64, CapacityPresenter::HostRoom) = {} of Int64 => CapacityPresenter::HostRoom) : Array(Attention)
          items = [] of Attention
          checks, others = alerts.partition(&.subject.starts_with?("doctor:"))
          others.each { |alert| items << alert_item(alert) }
          items << checks_item(checks) unless checks.empty?
          hosts.each { |host| items.concat(host_items(host)) }
          hosts.each { |host| rooms[host.id]?.try { |room| storage_item(host, room).try { |item| items << item } } }
          vms.each { |row| items.concat(vm_items(row)) }
          items.concat(backup_items(vms))
          items.concat(waiting_items)
          items.each_with_index.to_a.sort_by { |(item, index)| {RANK[item.kind]? || 3, index} }.map(&.first)
        end

        def self.checks_item(checks : Array(AlertRow)) : Attention
          names = checks.map { |alert| alert.message.sub(/\Adoctor check failed: /, "").split(":").first }
          shown = names.first(3).join(", ")
          shown += ", and #{names.size - 3} more" if names.size > 3
          title = checks.size == 1 ? "A panel host check is failing" : "#{checks.size} panel host checks are failing"
          Attention.new("danger", title, "#{shown.capitalize}. The oldest started #{Web.time_ago(checks.min_of(&.started_at))}.", "/monitoring", "Open alerts")
        end

        def self.alert_item(alert : AlertRow) : Attention
          detail = "Started #{Web.time_ago(alert.started_at)}."
          detail += " Acknowledged." if alert.acknowledged
          Attention.new("danger", alert.message, detail, "/monitoring", "Open alerts")
        end

        def self.host_items(host : Presenters::HostInventory::Row, now : Int64 = Time.utc.to_unix) : Array(Attention)
          items = [] of Attention
          return items if host.local?
          path = HostPresenter.path(host.id)
          case host.status
          when "offline"
            title = host.last_seen_at ? "#{host.name} hasn't checked in for #{Web.since_words(host.last_seen_at)}" : "#{host.name} has never checked in"
            if (seen = host.last_seen_at) && (alert_after = Checkins.offline_seconds) > now - seen
              vms = host.vm_count == 0 ? "It has no VMs." : "#{host.vm_count == 1 ? "Its VM" : "Its #{host.vm_count} VMs"} may still be fine."
              items << Attention.new("warning", title, "#{vms} Hot Dish raises an alert if it's still quiet after #{Web.since_words(0_i64, alert_after)}.", path, "Open host")
            else
              vms = host.vm_count == 0 ? "It has no VMs." : "Its #{host.vm_count == 1 ? "VM keeps" : "#{host.vm_count} VMs keep"} running."
              items << Attention.new("danger", title, "#{vms} The numbers here are the last ones it sent.", path, "Open host")
            end
          when "catching_up"
            items << Attention.new("warning", "#{host.name} is catching up", "It reconnected, so recent charts may have gaps for a few minutes.", path, "Open host")
          end
          version = host.agent_version
          if host.too_old?
            items << Attention.new("danger", "#{host.name} runs an agent that's too old to connect", "It needs #{Remote::MIN_AGENT_VERSION} or newer#{version ? ", and it has #{version}" : ""}.", HostPresenter.path(host.id, "agent"), "Open agent")
          elsif host.behind_panel?
            items << Attention.new("warning", "#{host.name} is on agent #{version}, the panel is on #{Hotdish::VERSION}", "Upgrade the agent to match the panel.", HostPresenter.path(host.id, "agent"), "Open agent")
          end
          items << Attention.new("warning", "#{host.name} isn't hardened", "Some hardening checks fail. Security, on its Maintenance tab, shows which.", HostPresenter.path(host.id, "security"), "Review") if host.needs_hardening
          items << Attention.new("warning", "#{host.name} needs an update to apply your hardening choices", "Its agent is too old to apply the hardening choices you set under Defaults.", HostPresenter.path(host.id, "security"), "Review") if host.choices_blocked
          items
        end

        def self.storage_item(host : Presenters::HostInventory::Row, room : CapacityPresenter::HostRoom) : Attention?
          disk = room.disk_bytes
          full = disk.physical_percent
          return unless full && disk.nearly_full?
          detail = if days = fill_days(host.id, disk.free)
                     "#{Web.bytes(disk.free)} free. At this week's rate it fills in about #{days} #{days == 1 ? "day" : "days"}."
                   else
                     "#{Web.bytes(disk.free)} free. Thin disks grow as their VMs write, so clear some space or move a VM off before it runs out."
                   end
          Attention.new("warning", "#{host.name} storage is #{full.round.to_i}% full", detail, HostPresenter.path(host.id), "Open host")
        end

        FILL_MIN_SPAN = 2_i64 * 86400
        FILL_WINDOW   = 7_i64 * 86400
        FILL_MAX_DAYS = 365

        def self.fill_days(host_id : Int64, free : Int64, now : Int64 = Time.utc.to_unix) : Int32?
          base = "SELECT ts, avg FROM metrics_1m WHERE host_id = ? AND subject = 'host' AND metric = 'storage_used' AND ts >= ? ORDER BY ts"
          first = Hotdish.db.reader.query_one?("#{base} ASC LIMIT 1", host_id, now - FILL_WINDOW, as: {Int64, Float64})
          last = Hotdish.db.reader.query_one?("#{base} DESC LIMIT 1", host_id, now - FILL_WINDOW, as: {Int64, Float64})
          fill_days_between(first, last, free)
        end

        def self.fill_days_between(first : {Int64, Float64}?, last : {Int64, Float64}?, free : Int64) : Int32?
          return unless first && last && free > 0
          span = last[0] - first[0]
          return if span < FILL_MIN_SPAN
          per_day = (last[1] - first[1]) / span * 86400
          return unless per_day > 0
          days = (free / per_day).ceil
          return if days > FILL_MAX_DAYS
          {days.to_i, 1}.max
        end

        def self.vm_items(row : VmRow) : Array(Attention)
          case row.state
          when "failed"
            [Attention.new("danger", "#{row.vm.name} failed to set up", "Open the VM for the details.", VMPresenter.path(row.vm.name), "Open VM")]
          when "crashed"
            [Attention.new("danger", "#{row.vm.name} crashed", "Open the VM for the details.", VMPresenter.path(row.vm.name), "Open VM")]
          else
            [] of Attention
          end
        end

        def self.backup_items(vms : Array(VmRow)) : Array(Attention)
          items = [] of Attention
          sql = <<-SQL
            SELECT b.kind, b.vm_name, b.error, COALESCE(b.finished_at, b.started_at), b.job_id,
              (SELECT MAX(COALESCE(g.finished_at, g.started_at)) FROM backups g
               WHERE g.vm_name = b.vm_name AND g.status = 'succeeded' AND (g.kind = 'database') = (b.kind = 'database'))
            FROM backups b
            WHERE b.status = 'failed'
              AND b.id = (
                SELECT x.id FROM backups x
                WHERE x.kind = b.kind AND x.vm_name = b.vm_name AND x.status IN ('succeeded', 'failed', 'pruned')
                ORDER BY x.started_at DESC, x.id DESC LIMIT 1
              )
            ORDER BY b.started_at DESC
            SQL
          Hotdish.db.reader.query_each(sql) do |rs|
            kind = rs.read(String)
            name = rs.read(String)
            error = rs.read(String?)
            at = rs.read(Int64)
            job_id = rs.read(Int64?)
            good_at = rs.read(Int64?)
            detail = backup_detail(error, at, good_at)
            backups_path = kind == "database" ? "/backups" : "/backups/vms/#{URI.encode_path_segment(name)}"
            href, action = job_id ? {"/jobs/#{job_id}", "See the log"} : {backups_path, "Open backups"}
            if kind == "database"
              items << Attention.new("danger", "Backup of the panel database failed", detail, href, action)
            elsif vms.any? { |row| row.vm.name == name }
              items << Attention.new("danger", "Backup of #{name} failed", detail, href, action)
            end
          end
          if !vms.empty? && !BackupsPresenter.readiness.s3
            items << Attention.new("warning", "No backup destination is set up", "Choose rsync.net, SFTP or S3 under Integrations.", "/system/integrations/destinations", "Add destination")
          end
          items
        end

        def self.backup_detail(error : String?, at : Int64, good_at : Int64?) : String
          why = reason(error).strip
          why = "It failed #{Web.time_ago(at)}." if why.empty?
          last = good_at ? "The last good backup is #{Web.since_words(good_at)} old." : "There's no good backup yet."
          "#{why} #{last}"
        end

        def self.activity_entries(jobs : Array(Hotdish::Jobs::Job), limit : Int32 = RECENT_ACTIVITY) : Array(ActivityEntry)
          facts = ActivityText.backup_facts(jobs.select(&.kind.==("backup")).map(&.id))
          groups = [] of Array(Hotdish::Jobs::Job)
          jobs.each do |job|
            scheduled = job.kind == "backup" && facts[job.id]?.try(&.kind) == "scheduled"
            last = groups.last?
            if scheduled && last && last.first.kind == "backup" && facts[last.first.id]?.try(&.kind) == "scheduled" && (last.first.created_at - job.created_at).abs <= BATCH_WINDOW
              last << job
            else
              break if groups.size >= limit
              groups << [job]
            end
          end
          groups.map { |group| group.size == 1 ? ActivityEntry.new(group.first.created_at, group.first) : batch_entry(group, facts) }
        end

        private def self.batch_entry(jobs : Array(Hotdish::Jobs::Job), facts : Hash(Int64, ActivityText::BackupFact)) : ActivityEntry
          done = jobs.count(&.status.==("succeeded"))
          failed = jobs.count(&.status.==("failed"))
          running = jobs.count(&.status.in?("running", "queued", "waiting"))
          sent = jobs.sum(0_i64) { |job| job.status == "succeeded" ? (facts[job.id]?.try(&.size_bytes) || 0_i64) : 0_i64 }
          ActivityEntry.new(jobs.min_of(&.created_at), jobs.last, BackupBatch.new(jobs.size, done, failed, running, sent))
        end

        def self.batch_parts(batch : BackupBatch) : Array({String, Bool})
          parts = [] of {String, Bool}
          parts << {"#{batch.running} running", false} if batch.running > 0
          parts << {"#{batch.done} done", false} if batch.done > 0
          parts << {"#{batch.failed} failed", true} if batch.failed > 0
          parts << {"#{Web.bytes(batch.sent_bytes)} sent", false} if batch.sent_bytes > 0
          parts
        end

        SETUP_KINDS = SetupSteps::SETUP_KINDS

        def self.activity_line(job : Hotdish::Jobs::Job, marks : Array(Hotdish::Jobs::PhaseMark) = [] of Hotdish::Jobs::PhaseMark) : ActivityLine
          by = "by #{job.actor}"
          case job.status
          when "failed"
            why = reason(job.error).strip
            ActivityLine.new(why.empty? ? "Failed" : "Failed: #{why}", true)
          when "running"
            ActivityLine.new("Running, #{progress(job, marks)}#{by}", false)
          when "waiting"
            ActivityLine.new("Waiting for a free slot, #{by}", false)
          when "queued"
            ActivityLine.new("Queued, #{by}", false)
          when "cancelled"
            ActivityLine.new("Cancelled, #{by}", false)
          else
            took = job.started_at.try { |started| job.finished_at.try { |finished| finished - started } }
            ActivityLine.new(took ? "Done in #{Web.duration(took)}, #{by}" : "Done, #{by}", false)
          end
        end

        def self.activity(job : Hotdish::Jobs::Job) : ActivityLine
          activity_line(job, job.status == "running" && SETUP_KINDS.includes?(job.kind) ? Hotdish::Jobs.phases(job.id) : [] of Hotdish::Jobs::PhaseMark)
        end

        private def self.progress(job : Hotdish::Jobs::Job, marks : Array(Hotdish::Jobs::PhaseMark)) : String
          if SETUP_KINDS.includes?(job.kind)
            if text = shown_step_text(job, marks)
              return "#{text}, "
            end
            steps = SetupSteps.steps_for(SetupSteps.kind_for(job.kind))
            current = marks.reverse.compact_map { |mark| SetupSteps.step_for(job.kind, mark.phase) }.first?
            index = current.try { |step| steps.index { |entry| entry.key == step.key } }
            return "step #{index + 1} of #{steps.size}, " if index
          end
          percent = job.percent
          percent ? "#{percent.round.to_i}% done, " : ""
        end

        private def self.shown_step_text(job : Hotdish::Jobs::Job, marks : Array(Hotdish::Jobs::PhaseMark)) : String?
          return if marks.empty?
          vm = job.vm_id.try { |id| Hotdish::VMs::Repo.find?(id) } || return
          image = Hotdish::VMs::Images.find?(vm.image_id) || return
          SetupSteps.step_text(SetupSteps.build(job, SetupSteps.facts_for(vm, image.name), marks))
        end

        def self.reason(error : String?) : String
          line = error.try(&.lines.first?.try(&.strip)) || ""
          return "" if line.empty?
          line = "#{line[0, ERROR_LIMIT].rstrip}..." if line.size > ERROR_LIMIT
          " #{VMPresenter.sentence(line)}"
        end

        def self.waiting_items : Array(Attention)
          items = [] of Attention
          limit = Hotdish::Jobs::Slots.limit
          sql = "SELECT j.host_id, h.name, COUNT(*) FROM jobs j JOIN hosts h ON h.id = j.host_id WHERE j.status = 'waiting' GROUP BY j.host_id, h.name ORDER BY j.host_id"
          Hotdish.db.reader.query_each(sql) do |rs|
            id = rs.read(Int64)
            name = rs.read(String)
            count = rs.read(Int64)
            title = "#{count} #{count == 1 ? "job is" : "jobs are"} waiting for a free slot on #{name}"
            items << Attention.new("secondary", title, "Each host runs #{limit} heavy #{limit == 1 ? "job" : "jobs"} at a time.", "/jobs?status=waiting&host=#{id}", "See jobs")
          end
          items
        end
      end
    end
  end
end
