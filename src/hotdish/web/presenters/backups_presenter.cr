require "json"
require "uri"
require "../../backups/service"
require "../../jobs/runner"

module Hotdish
  module Web
    module BackupsPresenter
      alias BK = ::Hotdish::Backups

      NAME_LIMIT     = 40
      RESTORE_SUFFIX = "-restored"

      record Readiness, s3 : Bool, s3_unreadable : Bool, key : Bool, host_id : Int64? = nil do
        def ready? : Bool
          s3 && key
        end
      end

      record Item, backup : BK::Backup?, job : ::Hotdish::Jobs::Job? do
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
          backup.try(&.restorable?) || false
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
        host_name : String,
        next_address : String?,
        restore_name : String do
        def busy? : Bool
          items.any?(&.running?)
        end

        def empty? : Bool
          items.empty?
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

      def self.tab(vm : ::Hotdish::VMs::VM) : Tab
        _, next_at = BK::Service.last_and_next(vm.id)
        Tab.new(
          vm, readiness(vm.host_id), items(vm.id), BK::Service.schedule(vm.id), next_at,
          BK::Store.last_drill(vm.id), host_name(vm.host_id), next_address(vm.host_id), restore_name(vm.name)
        )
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
        pending + backups.map { |backup| Item.new(backup, backup.job_id.try { |id| active.find { |job| job.id == id } }) }
      end

      def self.job_kind(job : ::Hotdish::Jobs::Job) : String?
        JSON.parse(job.params)["kind"]?.try(&.as_s?)
      rescue JSON::ParseException
        nil
      end

      def self.host_name(host_id : Int64) : String
        Hotdish.db.reader.query_one?("SELECT name FROM hosts WHERE id = ?", host_id, as: String) || "its host"
      end

      def self.next_address(host_id : Int64) : String?
        Hotdish.db.reader.query_one?(<<-SQL, host_id, as: String)
          SELECT i.address FROM ips i JOIN subnets s ON s.id = i.subnet_id
          WHERE s.host_id = ? AND i.state = 'free' ORDER BY s.id, i.position LIMIT 1
          SQL
      end

      def self.restore_name(vm_name : String) : String
        base = vm_name[0, NAME_LIMIT - RESTORE_SUFFIX.size - 3].rstrip('-')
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
        weekly = schedule.keep_weekly > 0 ? " and #{schedule.keep_weekly} weekly" : ""
        "#{timing}, keeping #{schedule.keep_daily} daily#{weekly}."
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
          "SELECT COUNT(*) FROM jobs WHERE kind IN ('restore', 'backup_delete') AND status IN ('queued', 'running') AND json_extract(params, '$.backup_id') = ?",
          backup_id.to_s, as: Int64
        )
        drills = Hotdish.db.reader.query_one("SELECT COUNT(*) FROM drills WHERE backup_id = ? AND status = 'running'", backup_id, as: Int64)
        jobs + drills > 0
      end
    end
  end
end
