require "json"
require "uri"
require "../../backups/service"
require "../../jobs/runner"

module Hotdish
  module Web
    module BackupsPresenter
      alias BK = ::Hotdish::Backups

      NAME_LIMIT     = ::Hotdish::VMs::Names::LIMIT
      RESTORE_SUFFIX = "-restored"

      record Readiness, s3 : Bool, s3_unreadable : Bool, key : Bool, host_id : Int64? = nil do
        def ready? : Bool
          s3 && key
        end
      end

      record ChainInfo, full : Bool, earlier : Int32, restore_bytes : Int64, dependents : Int32, broken : Bool, base_at : Int64? do
        def needs_others? : Bool
          !full && earlier > 0
        end
      end

      record Item, backup : BK::Backup?, job : ::Hotdish::Jobs::Job?, chain : ChainInfo? = nil do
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
        stored_bytes : Int64? = nil do
        def busy? : Bool
          items.any?(&.running?)
        end

        def empty? : Bool
          items.empty?
        end

        def can_restore? : Bool
          !hosts.empty? && !free_addresses.empty?
        end
      end

      record HostChoice, id : Int64, name : String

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
        addresses, truncated = free_addresses(hosts.map(&.id), address_limit)
        Tab.new(
          vm, readiness(vm.host_id), items(vm.id), BK::Service.schedule(vm.id), next_at,
          BK::Store.last_drill(vm.id), hosts, vm.host_id, addresses, truncated, restore_name(vm.name), BK::Store.stored_bytes(vm.id)
        )
      end

      def self.restore_hosts : Array(HostChoice)
        closed = ::Hotdish::VMs::Intake.closed_ids
        ::Hotdish::Hosts.all.select { |host| host.online? && !closed.includes?(host.id) }.sort_by(&.id).map { |host| HostChoice.new(host.id, host.name) }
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
            infos[backup.id] = ChainInfo.new(true, 0, backup.size_bytes || 0_i64, dependents[backup.id], false, nil)
            next
          end
          members = walk(backup, by_id)
          if members
            earlier = members[0...-1]
            total = members.sum(0_i64) { |member| member.size_bytes || 0_i64 }
            infos[backup.id] = ChainInfo.new(false, earlier.size, total, dependents[backup.id], false, members.first.started_at)
          else
            infos[backup.id] = ChainInfo.new(false, 0, backup.size_bytes || 0_i64, dependents[backup.id], true, nil)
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
          IndexRow.new(machine, BK::Service.schedule(machine.id), BK::Store.latest(machine.id), next_at, BK::Store.last_drill(machine.id), job, host_ready)
        end
      end

      def self.totals : Totals
        bytes, count = Hotdish.db.reader.query_one(
          "SELECT COALESCE(SUM(size_bytes), 0), COUNT(*) FROM backups WHERE kind != 'database' AND status = 'succeeded'",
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

      def self.schedule_text(schedule : BK::Schedule) : String
        return "Scheduled backups are off." if schedule.off?
        hour = "#{schedule.hour.to_s.rjust(2, '0')}:00"
        timing = schedule.weekly? ? "Every #{BK::Schedule::WEEKDAYS[schedule.weekday]} at #{hour}" : "Every day at #{hour}"
        "#{timing}, keeping #{keep_list(schedule)}."
      end

      def self.keep_list(schedule : BK::Schedule) : String
        parts = ["#{schedule.keep_daily} daily"]
        parts << "#{schedule.keep_weekly} weekly" if schedule.keep_weekly > 0
        parts << "#{schedule.keep_monthly} monthly" if schedule.keep_monthly > 0
        parts.size == 1 ? parts.first : "#{parts[0...-1].join(", ")} and #{parts.last}"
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
        "/vms/#{URI.encode_path_segment(name)}?tab=backups"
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
