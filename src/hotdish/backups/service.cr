require "./backups"
require "./naming"
require "./manifest"
require "./store"
require "./s3_targets"
require "./due"
require "./retention"
require "./disk"
require "./qemu_img"
require "./netplan"
require "../os_profiles"
require "./mac"
require "./pruner"
require "./chain"
require "../vms/vlans"
require "../vms/networking"
require "../vms/names"
require "../vms/created_with"
require "../vms/intake"
require "../vms/moving"
require "../vms/limits"
require "../vms/service/config"

module Hotdish
  module Backups
    module Service
      NAME_PATTERN = VMs::Names::PATTERN

      def self.backup_now(vm : VMs::VM, actor : Audit::Actor, kind : String = "manual") : Int64
        target, host = begin
          preflight(vm)
        rescue ex : Error
          record_refusal(vm, kind, ex.message || "refused") if kind == "scheduled"
          raise ex
        end
        backup_id, prefix = Store.begin_backup(vm.host_id, vm.id, vm.name, kind, target.prefix, Time.utc) || raise Error.new("#{vm.name} already has a backup running or waiting to start")
        begin
          Audit.record("backup.start", actor, target: "vm:#{vm.name}", details: {"backup_id" => backup_id.to_s, "kind" => kind, "prefix" => prefix})
          vm_id = vm.id
          job_id = Jobs.enqueue("backup", host_id: vm.host_id, actor: actor, vm_id: vm.id, vm_name: vm.name, params: {"backup_id" => backup_id.to_s, "kind" => kind}, subject: backup_subject(backup_id, vm.name), slots: [vm.host_id]) do |reporter|
            run_backup(backup_id, vm_id, actor, reporter)
          end
          Store.attach_job(backup_id, job_id)
          job_id
        rescue ex
          Store.fail_backup(backup_id, "failed", ex.message || ex.class.name)
          raise ex
        end
      end

      private def self.backup_subject(backup_id : Int64, vm_name : String) : Jobs::Subject
        Store.backup(backup_id).try { |row| Jobs::Subject.backup(row.id, row.vm_name, row.started_at) } || Jobs::Subject.backup(backup_id, vm_name, Time.utc.to_unix)
      end

      def self.restore(backup_id : Int64, mode : String, confirm : String?, new_name : String?, actor : Audit::Actor, host_id : Int64? = nil, address : String? = nil) : Int64
        backup = Store.backup(backup_id) || raise NotFound.new("there's no backup #{backup_id}")
        raise Error.new("backup #{backup_id} is #{backup.status}, only successful VM backups can be restored") unless backup.restorable?
        case mode
        when "in_place"
          unless confirm && confirm == backup.vm_name
            raise ValidationError.new("restoring in place overwrites the disks of #{backup.vm_name}, type #{backup.vm_name} to confirm")
          end
          raise ValidationError.new("a host or address can only be picked when restoring as a new VM") if host_id || address.presence
        when "new"
          raise ValidationError.new("restoring as a new VM needs a name") if (new_name || "").strip.empty?
        else
          raise ValidationError.new("mode must be in_place or new")
        end
        target = S3Targets.for_host(backup.host_id)
        source = backup.vm_id.try { |id| VMs::Repo.find?(id) }
        mode == "in_place" ? restore_in_place(backup, source, target, actor) : restore_as_new(backup, source, target, new_name, actor, host_id || backup.host_id, address.presence)
      end

      def self.run_drill(vm : VMs::VM, actor : Audit::Actor = Audit::Actor.system) : Int64?
        backup = Store.latest_success(vm.id) || raise NotFound.new("#{vm.name} has no successful backup to run a drill on")
        target = S3Targets.for_host(backup.host_id)
        raise Error.new("#{vm.name} already has a restore drill running") if Store.running_drill?(vm.id)
        host = online_host(vm.host_id)
        vcpus = {vm.vcpus.to_i, 2}.min
        ram_mb = {vm.ram_mb.to_i64, 2048_i64}.min
        reasons = VMs::Capacity.check(host, vcpus, ram_mb, vm.disk_gb.to_i64 + manifest_disks(backup).sum(0_i64) { |entry| gb_for(entry.virtual_size) })
        unless reasons.empty?
          message = "the restore drill of #{vm.name} was skipped: #{reasons.join(", ")}"
          Store.insert_drill(vm.id, backup.id, "skipped", reasons.join(", "))
          Monitoring::Alerts.fire("drill_failed", "vm:#{vm.name}", message, vm.host_id)
          Audit.record("backup.drill", actor, target: "vm:#{vm.name}", details: {"skipped" => reasons.join(", ")}, result: Audit::Result::Failed)
          return nil
        end
        name = Naming.drill_name(vm.name, Time.utc)
        drill_request(vm, backup, host, name)
        drill_id = Store.insert_drill(vm.id, backup.id)
        Audit.record("backup.drill", actor, target: "vm:#{vm.name}", details: {"drill_id" => drill_id.to_s, "backup_id" => backup.id.to_s})
        vm_id = vm.id
        job_id = Jobs.enqueue("drill", host_id: vm.host_id, actor: actor, vm_id: vm.id, params: {"drill_id" => drill_id.to_s, "vm" => vm.name, "drill_vm" => name}, subject: Jobs::Subject.backup(backup.id, backup.vm_name, backup.started_at), slots: [vm.host_id]) do |reporter|
          run_drill_job(drill_id, vm_id, name, actor, reporter)
        end
        Store.attach_drill_job(drill_id, job_id)
        job_id
      end

      def self.drill_request(vm : VMs::VM, backup : Backup, host : Host, name : String) : HostTypes::RestoreRequest
        target = S3Targets.for_host(backup.host_id)
        vcpus = {vm.vcpus.to_i, 2}.min
        ram_mb = {vm.ram_mb.to_i64, 2048_i64}.min
        request = HostTypes::RestoreRequest.new(HostTypes::RestoreMode::Drill, vm.name, name, backup.object_prefix, target, Keys.age_identity, nil, vcpus, ram_mb, osinfo(vm.image_id), Settings.string("host.virt_type"), *expected(backup))
        request = request.copy_with(chain: chain_for(backup, host))
        with_data_disks(request, backup, host)
      end

      CANCELLABLE = {"backup", "restore", "drill", "db_backup"}

      def self.cancel(job_id : Int64, actor : Audit::Actor) : Bool
        job = Jobs.find(job_id)
        raise NotFound.new("job #{job_id} isn't a backup, restore or drill job") unless job && CANCELLABLE.includes?(job.kind)
        cancelled = Jobs.cancel(job_id)
        Audit.record("backup.cancel", actor, target: "job:#{job_id}", details: {"accepted" => cancelled.to_s})
        cancelled
      end

      def self.list(vm_id : Int64) : Array(Backup)
        Store.backups_for(vm_id)
      end

      def self.last_and_next(vm_id : Int64) : {Int64?, Int64?}
        last = Store.latest_success(vm_id).try { |backup| backup.finished_at || backup.started_at }
        {last, Due.next_slot(Store.schedule(vm_id), Time.local).try(&.to_unix)}
      end

      def self.last_and_next_all(vm_ids : Array(Int64)) : Hash(Int64, {Int64?, Int64?})
        result = {} of Int64 => {Int64?, Int64?}
        return result if vm_ids.empty?
        marks = vm_ids.map { "?" }.join(", ")
        args = vm_ids.map(&.as(DB::Any))
        last = {} of Int64 => Int64
        Hotdish.db.reader.query("SELECT vm_id, MAX(COALESCE(finished_at, started_at)) FROM backups WHERE status = 'succeeded' AND kind != 'database' AND vm_id IN (#{marks}) GROUP BY vm_id", args: args) do |rs|
          rs.each { last[rs.read(Int64)] = rs.read(Int64) }
        end
        schedules = {} of Int64 => Schedule
        Hotdish.db.reader.query("SELECT #{Schedule::COLUMNS} FROM backup_schedules WHERE vm_id IN (#{marks})", args: args) do |rs|
          rs.each do
            schedule = Schedule.from_rs(rs)
            schedules[schedule.vm_id] = schedule
          end
        end
        schedules.transform_values!(&.resolved)
        now = Time.local
        vm_ids.each do |id|
          schedule = schedules[id]? || Schedule.default(id)
          result[id] = {last[id]?, Due.next_slot(schedule, now).try(&.to_unix)}
        end
        result
      end

      def self.schedule(vm_id : Int64) : Schedule
        Store.schedule(vm_id)
      end

      KEEP_FULL_EVERY = -1

      def self.update_schedule(vm_id : Int64, frequency : String, hour : Int32, weekday : Int32, keep_daily : Int32, keep_weekly : Int32, drill_interval_days : Int32, actor : Audit::Actor, full_every_days : Int32? = KEEP_FULL_EVERY) : Schedule
        current = Store.schedule(vm_id)
        full_every_days = current.full_every_days if full_every_days == KEEP_FULL_EVERY
        schedule = current.copy_with(frequency: frequency, hour: hour, weekday: weekday, keep_daily: keep_daily, keep_weekly: keep_weekly,
          drill_interval_days: drill_interval_days, full_every_days: full_every_days, custom_timing: true, custom_retention: true)
        save_schedule(schedule, actor)
      end

      def self.save_schedule(schedule : Schedule, actor : Audit::Actor) : Schedule
        validate_schedule(schedule)
        schedule = schedule.resolved
        Store.save_schedule(schedule)
        name = VMs::Repo.find?(schedule.vm_id).try(&.name) || schedule.vm_id.to_s
        Audit.record("backup.schedule", actor, target: "vm:#{name}", details: schedule_details(schedule))
        Store.schedule(schedule.vm_id)
      end

      def self.use_defaults(vm_id : Int64, actor : Audit::Actor) : Schedule
        current = Store.schedule(vm_id)
        save_schedule(current.copy_with(full_every_days: nil, custom_timing: false, custom_retention: false, custom_size: false), actor)
      end

      def self.validate_schedule(schedule : Schedule) : Nil
        if schedule.custom_timing
          raise ValidationError.new("frequency has to be daily, weekly or off") unless Schedule::FREQUENCIES.includes?(schedule.frequency)
          raise ValidationError.new("hour has to be 0 to 23") unless (0..23).includes?(schedule.hour)
          raise ValidationError.new("weekday has to be 0 (Sunday) to 6 (Saturday)") unless (0..6).includes?(schedule.weekday)
        end
        if schedule.custom_retention
          raise ValidationError.new("keep daily has to be at least 1") if schedule.keep_daily < 1
          raise ValidationError.new("keep daily can't go above #{ScheduleDefaults::KEEP_DAILY_MAX}") if schedule.keep_daily > ScheduleDefaults::KEEP_DAILY_MAX
          raise ValidationError.new("keep weekly has to be 0 to #{ScheduleDefaults::KEEP_WEEKLY_MAX}") unless (0..ScheduleDefaults::KEEP_WEEKLY_MAX).includes?(schedule.keep_weekly)
          raise ValidationError.new("keep monthly has to be 0 to #{ScheduleDefaults::KEEP_MONTHLY_MAX}") unless (0..ScheduleDefaults::KEEP_MONTHLY_MAX).includes?(schedule.keep_monthly)
          if days = schedule.max_age_days
            raise ValidationError.new("maximum age has to be 1 to #{ScheduleDefaults::MAX_AGE_MAX} days, or blank for no limit") unless (1..ScheduleDefaults::MAX_AGE_MAX).includes?(days)
          end
        end
        if schedule.custom_size
          if gb = schedule.max_size_gb
            raise ValidationError.new("maximum size has to be 1 to #{ScheduleDefaults::SIZE_GB_MAX} GB, or blank for no limit") unless (1..ScheduleDefaults::SIZE_GB_MAX).includes?(gb)
          end
        end
        raise ValidationError.new("drill interval has to be 0 to 365 days, and 0 turns drills off") unless (0..365).includes?(schedule.drill_interval_days)
        if days = schedule.full_every_days
          unless (0..Schedule::FULL_EVERY_MAX).includes?(days)
            raise ValidationError.new("full backup interval has to be 0 to #{Schedule::FULL_EVERY_MAX} days, and 0 makes every backup a full copy")
          end
        end
      end

      private def self.schedule_details(schedule : Schedule) : Hash(String, String)
        {
          "summary"             => schedule.summary,
          "keep_daily"          => schedule.keep_daily.to_s,
          "keep_weekly"         => schedule.keep_weekly.to_s,
          "keep_monthly"        => schedule.keep_monthly.to_s,
          "max_age_days"        => schedule.max_age_days.try(&.to_s) || "none",
          "max_size_gb"         => schedule.max_size_gb.try(&.to_s) || "none",
          "drill_interval_days" => schedule.drill_interval_days.to_s,
          "full_every_days"     => schedule.full_every_days.try(&.to_s) || "default",
          "uses_defaults"       => Schedule::GROUPS.select { |group| schedule.uses_defaults?(group) }.join(" ").presence || "none",
        }
      end

      def self.drills(vm_id : Int64) : Array(Drill)
        Store.drills(vm_id)
      end

      def self.valid_name?(name : String) : Bool
        VMs::Names.valid?(name)
      end

      private def self.chain_plan(vm : VMs::VM, host : Host) : HostTypes::ChainPlan?
        Chain.plan(vm, host, Store.schedule(vm.id))
      rescue ex
        Log.warn { "couldn't plan a changes-only backup of #{vm.name}, taking a full one instead: #{ex.message}" }
        nil
      end

      def self.chain_for(backup : Backup, host : Host) : Array(HostTypes::ChainPiece)
        pieces = Chain.earlier_pieces(backup)
        return pieces if pieces.empty? || host.backup_chains?
        raise Unavailable.new("update #{host.name} first, its agent is too old to restore a backup that builds on earlier backups")
      end

      private def self.preflight(vm : VMs::VM) : {HostTypes::S3Target, Host}
        raise Error.new("#{vm.name} is moving to another host, back it up once the move finishes") if VMs::Moving.active?(vm.id)
        raise Error.new("#{vm.name} is in rescue mode, so backups are paused, leave rescue mode first") if in_rescue?(vm.id)
        target = S3Targets.for_host(vm.host_id)
        host = online_host(vm.host_id)
        check_capacity(host, vm)
        {target, host}
      end

      def self.data_disk_gb(vm_id : Int64) : Int64
        Hotdish.db.reader.query_one("SELECT COALESCE(SUM(size_gb), 0) FROM vm_disks WHERE vm_id = ?", vm_id, as: Int64)
      end

      def self.restore_disks(backup : Backup) : Array(HostTypes::RestoreDisk)
        manifest_disks(backup).map do |entry|
          HostTypes::RestoreDisk.new(entry.name, entry.object, entry.sha256, entry.size_bytes, entry.virtual_size, entry.source_bytes)
        end
      end

      def self.manifest_disks(backup : Backup) : Array(Manifest::DiskEntry)
        text = backup.manifest || return [] of Manifest::DiskEntry
        list = JSON.parse(text)["disks"]?.try(&.as_a?) || return [] of Manifest::DiskEntry
        list.map { |item| Manifest::DiskEntry.from_json(item.to_json) }
      rescue JSON::ParseException | JSON::SerializableError
        raise Error.new("backup #{backup.id} lists its extra disks in a way Hot Dish can't read, so it can't be used")
      end

      private def self.data_disks_for(backup : Backup, host : Host) : Array(HostTypes::RestoreDisk)
        disks = restore_disks(backup)
        if !disks.empty? && !host.data_disks_ready?
          raise Unavailable.new("update #{host.name} first, its agent is too old to restore a backup with extra disks")
        end
        disks
      end

      private def self.with_data_disks(request : HostTypes::RestoreRequest, backup : Backup, host : Host) : HostTypes::RestoreRequest
        disks = data_disks_for(backup, host)
        disks.empty? ? request : request.copy_with(data_disks: disks)
      end

      private def self.record_restored_disks(vm_id : Int64, backup : Backup) : Nil
        manifest_disks(backup).each do |entry|
          Hotdish.db.writer.exec(<<-SQL, vm_id, entry.name, entry.target, gb_for(entry.virtual_size))
            INSERT INTO vm_disks (vm_id, name, target, size_gb) VALUES (?, ?, ?, ?)
            ON CONFLICT (vm_id, name) DO UPDATE SET size_gb = excluded.size_gb, updated_at = unixepoch()
            SQL
        end
      end

      private def self.gb_for(bytes : Int64) : Int64
        {(bytes + GIB - 1) // GIB, 1_i64}.max
      end

      private def self.in_rescue?(vm_id : Int64) : Bool
        !Hotdish.db.reader.query_one?("SELECT 1 FROM vm_rescues WHERE vm_id = ?", vm_id, as: Int64).nil?
      end

      private def self.online_host(host_id : Int64) : Host
        host = Hosts.get?(host_id) || raise Unavailable.new("the host isn't connected")
        raise Unavailable.new("host #{host.name} is offline") unless host.online?
        host
      end

      private def self.check_capacity(host : Host, vm : VMs::VM) : Nil
        reasons = VMs::Capacity.check(host, 0, 0_i64, 0_i64, scratch_bytes: (vm.disk_gb.to_i64 + data_disk_gb(vm.id)) * GIB)
        raise CapacityError.new(reasons.join(", ")) unless reasons.empty?
      end

      private def self.record_refusal(vm : VMs::VM, kind : String, message : String) : Nil
        id = Store.insert_backup(vm.host_id, vm.id, vm.name, kind, "")
        Store.fail_backup(id, "failed", message)
        Monitoring::Alerts.fire("backup_failed", "vm:#{vm.name}", "the backup of #{vm.name} didn't start: #{message}", vm.host_id)
      end

      private def self.manifest_extra(vm : VMs::VM) : Hash(String, String)
        extra = {} of String => String
        if ip = vm.ip_address
          extra["ip"] = ip
        end
        image = Hotdish.db.reader.query_one?("SELECT name FROM images WHERE id = ?", vm.image_id, as: String)
        extra["image"] = image if image
        osinfo = Hotdish.db.reader.query_one?("SELECT osinfo FROM images WHERE id = ?", vm.image_id, as: String)
        extra["osinfo"] = osinfo if osinfo
        scripts = [] of String
        scripts << "baseline" if vm.baseline
        scripts.concat(Hotdish.db.reader.query_all(<<-SQL, vm.id, as: String))
          SELECT s.name FROM vm_scripts vs JOIN scripts s ON s.id = vs.script_id WHERE vs.vm_id = ? ORDER BY vs.position
          SQL
        extra["script"] = scripts.join(", ") unless scripts.empty?
        extra["vcpus"] = vm.vcpus.to_s
        extra["ram_mb"] = vm.ram_mb.to_s
        extra["disk_gb"] = vm.disk_gb.to_s
        held = VMs::IpPool.addresses_for(vm.id)
        extra["ipv4_count"] = held.count { |entry| !entry.ipv6? }.to_s
        extra["ipv6_count"] = held.count(&.ipv6?).to_s
        limits = VMs::Limits.for(vm.id)
        extra["limits"] = limits.to_json unless limits.none?
        extra
      end

      private def self.expected(backup : Backup) : {String, Int64, Int64, Int64}
        sha256 = backup.sha256 || raise Error.new("backup #{backup.id} has no recorded checksum, so it can't be restored")
        size = backup.size_bytes || raise Error.new("backup #{backup.id} has no recorded size, so it can't be restored")
        text = backup.manifest || raise Error.new("backup #{backup.id} has no recorded manifest, so it can't be restored")
        parsed = begin
          JSON.parse(text)
        rescue JSON::ParseException
          raise Error.new("backup #{backup.id} has an unreadable manifest, so it can't be restored")
        end
        virtual_size = parsed["source_disk_virtual_size"]?.try(&.as_i64?)
        source_bytes = parsed["source_disk_bytes"]?.try(&.as_i64?)
        raise Error.new("backup #{backup.id} has no recorded disk size, so it can't be restored") unless virtual_size && source_bytes
        {sha256, size, virtual_size, source_bytes}
      end

      private def self.restore_osinfo(source : VMs::VM?, manifest : Manifest, image_id : Int64) : String
        if from = source
          installed = Hotdish.db.reader.query_one?("SELECT osinfo FROM vm_iso_installs WHERE vm_id = ?", from.id, as: String)
          return installed if installed
          return osinfo(image_id)
        end
        manifest.extra["osinfo"]?.try(&.presence) || osinfo(image_id)
      end

      ISO_IMAGE_NAMES = Set{"iso", "iso-arm64"}

      def self.guest_network_for(image_id : Int64) : String
        row = Hotdish.db.reader.query_one?("SELECT name, family, version FROM images WHERE id = ?", image_id, as: {String, String, String})
        return OsProfiles::NETPLAN unless row
        name, family, version = row
        return "none" if ISO_IMAGE_NAMES.includes?(name)
        profile = OsProfiles.for_image?(name) || OsProfiles.for_family?(family, version)
        profile && profile.network_manager? ? OsProfiles::NETWORK_MANAGER : OsProfiles::NETPLAN
      end

      def self.expects_agent?(vm_id : Int64?, image_id : Int64) : Bool
        name = Hotdish.db.reader.query_one?("SELECT name FROM images WHERE id = ?", image_id, as: String) || ""
        return true unless ISO_IMAGE_NAMES.includes?(name)
        return false unless vm_id
        Hotdish.db.reader.query_one?("SELECT agent_seen_at IS NOT NULL FROM vm_iso_installs WHERE vm_id = ?", vm_id, as: Bool) || false
      end

      private def self.osinfo(image_id : Int64) : String
        Hotdish.db.reader.query_one?("SELECT osinfo FROM images WHERE id = ?", image_id, as: String) || "generic"
      end

      def self.run_backup(backup_id : Int64, vm_id : Int64?, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
        backup = Store.backup(backup_id) || raise NotFound.new("there's no backup #{backup_id}")
        settle_backup(backup_id, backup.vm_name, backup.host_id, actor) do
          reporter.check_cancelled!
          vm = vm_id.try { |id| VMs::Repo.find?(id) } || raise Error.new("#{backup.vm_name} was deleted before its backup started")
          host = online_host(vm.host_id)
          target = S3Targets.for_host(vm.host_id)
          plan = chain_plan(vm, host)
          Store.plan_parent(backup_id, plan.try(&.parent).try(&.object_prefix))
          request = HostTypes::BackupRequest.new(vm.name, backup.object_prefix, target, Keys.age_recipient, manifest_extra(vm), plan)
          host.backup(request, reporter)
        end
        after_backup(backup_id, vm_id || backup.vm_id || 0_i64, backup.vm_name, actor, reporter)
      end

      def self.settle_backup(backup_id : Int64, vm_name : String, host_id : Int64, actor : Audit::Actor, & : -> HostTypes::BackupResult) : Nil
        result = yield
        unless Store.succeed_backup(backup_id, result)
          raise Error.new(Store.backup(backup_id).try(&.error) || "the panel couldn't verify the backup's list of earlier backups")
        end
      rescue ex : Jobs::Cancelled
        Store.fail_backup(backup_id, "cancelled", "cancelled")
        Audit.record("backup.cancelled", actor, target: "vm:#{vm_name}", details: {"backup_id" => backup_id.to_s})
        raise ex
      rescue ex
        message = ex.message || ex.class.name
        Store.fail_backup(backup_id, "failed", message)
        Audit.record("backup.complete", actor, target: "vm:#{vm_name}", details: {"backup_id" => backup_id.to_s, "error" => message}, result: Audit::Result::Failed)
        Monitoring::Alerts.fire("backup_failed", "vm:#{vm_name}", "the backup of #{vm_name} failed: #{message}", host_id)
        raise ex
      end

      def self.after_backup(backup_id : Int64, vm_id : Int64, vm_name : String, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
        backup = Store.backup(backup_id)
        guarded("audit") { Audit.record("backup.complete", actor, target: "vm:#{vm_name}", details: {"backup_id" => backup_id.to_s, "size_bytes" => backup.try(&.size_bytes).to_s, "sha256" => backup.try(&.sha256).to_s}) }
        guarded("alert resolve") { Monitoring::Alerts.resolve("backup_failed", "vm:#{vm_name}") }
        guarded("prune") { Pruner.run(vm_id, vm_name, reporter) }
      end

      private def self.guarded(what : String, &) : Nil
        yield
      rescue ex
        Log.error(exception: ex) { "the backup finished but the #{what} step failed" }
      end

      def self.run_drill_job(drill_id : Int64, vm_id : Int64?, name : String, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
        drill = Store.drill(drill_id) || raise NotFound.new("there's no drill #{drill_id}")
        vm = vm_id.try { |id| VMs::Repo.find?(id) }
        unless vm
          Store.finish_drill(drill_id, "failed", "the VM was deleted before the drill started")
          raise Error.new("the VM was deleted before the drill started")
        end
        begin
          reporter.check_cancelled!
          backup = drill.backup_id.try { |id| Store.backup(id) } || raise NotFound.new("the backup this drill was testing no longer exists")
          host = online_host(vm.host_id)
          host.restore(drill_request(vm, backup, host, name), reporter)
          Store.finish_drill(drill_id, "passed", nil)
          Audit.record("backup.drill_result", actor, target: "vm:#{vm.name}", details: {"drill_id" => drill_id.to_s, "result" => "passed"})
          Monitoring::Alerts.resolve("drill_failed", "vm:#{vm.name}")
          Monitoring::Alerts.resolve("drill_overdue", "vm:#{vm.name}")
        rescue ex : Jobs::Cancelled
          Store.finish_drill(drill_id, "failed", "cancelled")
          raise ex
        rescue ex
          message = ex.message || ex.class.name
          Store.finish_drill(drill_id, "failed", message)
          Audit.record("backup.drill_result", actor, target: "vm:#{vm.name}", details: {"drill_id" => drill_id.to_s, "error" => message}, result: Audit::Result::Failed)
          Monitoring::Alerts.fire("drill_failed", "vm:#{vm.name}", "restore drill of #{vm.name} failed: #{message}", vm.host_id)
          raise ex
        end
      end

      private def self.restore_in_place(backup : Backup, source : VMs::VM?, target : HostTypes::S3Target, actor : Audit::Actor) : Int64
        vm = source || raise NotFound.new("the VM this backup came from no longer exists, restore it as a new VM instead")
        raise ProtectedError.new("#{vm.name} is protected, turn protection off before restoring over it") if vm.protected
        raise Error.new("#{vm.name} is in rescue mode, leave rescue mode first, then restore over it") if in_rescue?(vm.id)
        host = online_host(vm.host_id)
        in_place_request(vm, backup, host)
        Chain.reset(vm.id, "restored in place")
        Audit.record("backup.restore", actor, target: "vm:#{vm.name}", details: {"backup_id" => backup.id.to_s, "mode" => "in_place"})
        vm_id = vm.id
        vm_name = vm.name
        backup_id = backup.id
        Jobs.enqueue("restore", host_id: vm.host_id, actor: actor, vm_id: vm.id, vm_name: vm.name, params: {"backup_id" => backup.id.to_s, "mode" => "in_place"}, subject: Jobs::Subject.backup(backup.id, backup.vm_name, backup.started_at), slots: [vm.host_id]) do |reporter|
          run_restore_in_place(backup_id, vm_id, vm_name, actor, reporter)
        end
      end

      def self.in_place_request(vm : VMs::VM, backup : Backup, host : Host) : HostTypes::RestoreRequest
        target = S3Targets.for_host(backup.host_id)
        request = HostTypes::RestoreRequest.new(HostTypes::RestoreMode::InPlace, vm.name, vm.name, backup.object_prefix, target, Keys.age_identity, nil, vm.vcpus.to_i, vm.ram_mb.to_i64, osinfo(vm.image_id), Settings.string("host.virt_type"), *expected(backup), wait_for_agent: expects_agent?(vm.id, vm.image_id))
        have = Hotdish.db.reader.query_all("SELECT name FROM vm_disks WHERE vm_id = ?", vm.id, as: String)
        missing = manifest_disks(backup).map(&.name).reject { |disk| have.includes?(disk) }
        unless missing.empty?
          raise Error.new("this backup has #{missing.size == 1 ? "a disk" : "disks"} called #{missing.join(", ")} that #{vm.name} no longer has, so it can't be restored in place, restore it as a new VM instead")
        end
        request = request.copy_with(chain: chain_for(backup, host))
        with_data_disks(request, backup, host)
      end

      def self.run_restore_in_place(backup_id : Int64, vm_id : Int64?, vm_name : String, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
        id = vm_id || raise Error.new("#{vm_name} was deleted before the restore started")
        used = nil.as(Host?)
        settle_restore_in_place(id, vm_name, backup_id, actor) do
          reporter.check_cancelled!
          vm = VMs::Repo.find?(id) || raise Error.new("#{vm_name} was deleted before the restore started")
          backup = Store.backup(backup_id) || raise NotFound.new("there's no backup #{backup_id}")
          host = online_host(vm.host_id)
          used = host
          host.restore(in_place_request(vm, backup, host), reporter)
          record_restored_disks(vm.id, backup)
          Hotdish.db.writer.exec("UPDATE vm_iso_installs SET ejected_at = unixepoch() WHERE vm_id = ? AND ejected_at IS NULL", vm.id)
        end
        used.try { |host| VMs::Limits.reapply(host, id, reporter) }
        used.try { |host| VMs::Service.reapply_autostart(host, id, reporter) }
      end

      def self.settle_restore_in_place(vm_id : Int64, vm_name : String, backup_id : Int64, actor : Audit::Actor, &) : Nil
        yield
        Hotdish.db.writer.exec("UPDATE vms SET desired_state = 'running', updated_at = unixepoch() WHERE id = ?", vm_id)
        Audit.record("backup.restored", actor, target: "vm:#{vm_name}", details: {"backup_id" => backup_id.to_s, "mode" => "in_place"})
      rescue ex : Jobs::Cancelled
        raise ex
      rescue ex
        Audit.record("backup.restored", actor, target: "vm:#{vm_name}", details: {"backup_id" => backup_id.to_s, "mode" => "in_place", "error" => ex.message.to_s}, result: Audit::Result::Failed)
        raise ex
      end

      private def self.restore_as_new(backup : Backup, source : VMs::VM?, target : HostTypes::S3Target, new_name : String?, actor : Audit::Actor, host_id : Int64, picked : String?) : Int64
        name = (new_name || "").strip.downcase
        raise ValidationError.new("give the new VM a name") if name.empty?
        raise ValidationError.new(VMs::Names::RULES) unless valid_name?(name)
        raise ValidationError.new("a VM named #{name} already exists") if VMs::Repo.find_by_name?(name)
        manifest = backup.manifest.try { |text| Manifest.parse(text) } || raise Error.new("backup #{backup.id} has no manifest")
        raise ValidationError.new("there's no host with id #{host_id}") unless host_name?(host_id)
        raise ValidationError.new(VMs::Intake.message(host_name?(host_id).to_s)) unless VMs::Intake.accepts?(host_id)
        host = online_host(host_id)
        pieces = chain_for(backup, host)
        source_host = host_name?(backup.host_id) || "host #{backup.host_id}"
        vcpus = source.try(&.vcpus.to_i) || manifest.extra["vcpus"]?.try(&.to_i?) || Settings.int("vm.vcpus")
        ram_mb = source.try(&.ram_mb.to_i64) || manifest.extra["ram_mb"]?.try(&.to_i64?) || Settings.int("vm.ram_mb").to_i64
        disk_gb = source.try(&.disk_gb.to_i64) || manifest.extra["disk_gb"]?.try(&.to_i64?) || Settings.int("vm.disk_gb").to_i64
        known_image = source.try(&.image_id) || manifest.image.try { |image| Hotdish.db.reader.query_one?("SELECT id FROM images WHERE name = ?", image, as: Int64) }
        image_id = known_image || Hotdish.db.reader.query_one("SELECT id FROM images ORDER BY id LIMIT 1", as: Int64)
        check_arch(backup, known_image, source_host, host) unless host_id == backup.host_id
        reasons = VMs::Capacity.check(host, vcpus, ram_mb, disk_gb + manifest_disks(backup).sum(0_i64) { |entry| gb_for(entry.virtual_size) })
        raise CapacityError.new(reasons.join(", ")) unless reasons.empty?
        cross = host_id != backup.host_id
        if cross && !host.restores_from_urls?
          raise Unavailable.new("update #{host.name} first, its agent is too old to restore a backup from another host")
        end
        data_disks = data_disks_for(backup, host)
        guest_network = guest_network_for(image_id)
        if guest_network != OsProfiles::NETPLAN && !host.supports?("os_profiles")
          raise Unavailable.new("update #{host.name} first, its agent is too old to restore this VM as a new one")
        end
        mac = fresh_mac
        notes = "restored from #{backup.vm_name} backup #{Naming.timestamp(backup.started_time)}"
        vm_id = Hotdish.db.writer.exec(<<-SQL, host_id, name, mac, image_id, source.try(&.script_id), source.try { |vm| vm.baseline ? 1 : 0 } || 1, source.try { |vm| vm.protected ? 1 : 0 } || 1, vcpus, ram_mb, disk_gb, notes).last_insert_id
          INSERT INTO vms (host_id, name, mac, image_id, script_id, baseline, protected, vcpus, ram_mb, disk_gb, desired_state, status, notes)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'running', 'provisioning', ?)
          SQL
        username = source.try(&.username).presence || VMs::Images.find?(image_id).try { |image| VMs::Images.username_for(image) } || Settings.string("vm.username")
        Hotdish.db.writer.exec("UPDATE vms SET username = ? WHERE id = ?", username, vm_id)
        Hotdish.db.writer.exec("UPDATE vms SET created_with = ? WHERE id = ?", VMs::CreatedWith.snapshot(host_id), vm_id)
        if source.nil? && (saved = manifest.extra["limits"]?)
          VMs::Limits.save(vm_id, VMs::Limits.parse(saved))
        end
        if source
          VMs::Limits.copy(source.id, vm_id)
          Hotdish.db.writer.exec("INSERT INTO vm_scripts (vm_id, script_id, position) SELECT ?, script_id, position FROM vm_scripts WHERE vm_id = ?", vm_id, source.id)
        end
        record_restored_disks(vm_id, backup)
        if source
          Hotdish.db.writer.exec("UPDATE vm_disks SET formatted = COALESCE((SELECT s.formatted FROM vm_disks s WHERE s.vm_id = ? AND s.name = vm_disks.name), 0) WHERE vm_id = ?", source.id, vm_id)
        end
        v6_only = picked.nil? && source.try { |vm| vm.ip_address.nil? && !vm.ipv6_address.nil? } || false
        picked_v6 = picked.try { |text| VMs::IPv6.family(text) == 6 } || false
        v6_ready = (v6_only || picked_v6 || VMs::IpPool.ipv6_block?(host_id)) && host.ipv6?
        if (v6_only || picked_v6) && !v6_ready
          Hotdish.db.writer.exec("DELETE FROM vms WHERE id = ?", vm_id)
          raise Unavailable.new(host.ipv6_update_message)
        end
        address, ipv6 = begin
          main = if v6_only || picked_v6
                   VMs::IpPool.reserve_ipv6(host_id, vm_id, picked, VMs::IpPool::VlanMatch.any, true)
                 else
                   VMs::IpPool.reserve(host_id, vm_id, picked)
                 end
          extra = if !main.ipv6? && v6_ready && VMs::IpPool.ipv6_block?(host_id, VMs::IpPool::VlanMatch.only(main.vlan))
                    VMs::IpPool.reserve_ipv6(host_id, vm_id, nil, VMs::IpPool::VlanMatch.only(main.vlan))
                  end
          reserve_restore_extras(host_id, vm_id, (main.provider_mac || mac).downcase, main, extra, address_counts(source, manifest), v6_ready)
          {main, extra}
        rescue ex
          VMs::IpPool.release(vm_id)
          Hotdish.db.writer.exec("DELETE FROM vms WHERE id = ?", vm_id)
          raise ex
        end
        if provider_mac = address.provider_mac
          mac = provider_mac.downcase
          Hotdish.db.writer.exec("UPDATE vms SET mac = ? WHERE id = ?", mac, vm_id)
        end
        if (from = source) && ISO_IMAGE_NAMES.includes?(Hotdish.db.reader.query_one?("SELECT name FROM images WHERE id = ?", image_id, as: String) || "")
          Hotdish.db.writer.exec(<<-SQL, vm_id, from.id)
            INSERT OR IGNORE INTO vm_iso_installs (vm_id, iso_id, iso_name, drivers_iso_id, drivers_iso_name, firmware, windows, tpm, osinfo, agent_seen_at, ejected_at)
            SELECT ?, NULL, iso_name, NULL, drivers_iso_name, firmware, windows, tpm, osinfo, agent_seen_at, unixepoch() FROM vm_iso_installs WHERE vm_id = ?
            SQL
        end
        hosts = {"source_host" => source_host, "target_host" => host.name}
        Audit.record("backup.restore", actor, target: "vm:#{name}", details: {"backup_id" => backup.id.to_s, "mode" => "new", "source" => backup.vm_name, "ip" => address.address, "ipv6" => ipv6.try(&.address) || ""}.merge(hosts))
        address_id = address.id
        ipv6_id = ipv6.try(&.id)
        params = {"backup_id" => backup.id.to_s, "mode" => "new", "source" => backup.vm_name, "address_id" => address_id.to_s}.merge(hosts)
        ipv6_id.try { |id| params["ipv6_id"] = id.to_s }
        backup_id = backup.id
        Jobs.enqueue("restore", host_id: host_id, actor: actor, vm_id: vm_id, vm_name: name, params: params, subject: Jobs::Subject.backup(backup.id, backup.vm_name, backup.started_at), slots: [host_id]) do |reporter|
          run_restore_new(vm_id, name, backup_id, address, ipv6, actor, reporter)
        end
      end

      private def self.address_counts(source : VMs::VM?, manifest : Manifest) : {Int32, Int32}
        if source
          held = VMs::IpPool.addresses_for(source.id)
          return {held.count { |entry| !entry.ipv6? }, held.count(&.ipv6?)} unless held.empty?
        end
        v4 = manifest.extra["ipv4_count"]?.try(&.to_i?) || 1
        v6 = manifest.extra["ipv6_count"]?.try(&.to_i?) || 0
        {v4, v6}
      end

      private def self.reserve_restore_extras(host_id : Int64, vm_id : Int64, mac : String, main : VMs::IpPool::Address, lead6 : VMs::IpPool::Address?, counts : {Int32, Int32}, v6_ready : Bool) : Nil
        same_vlan = VMs::IpPool::VlanMatch.only(main.vlan)
        more4 = counts[0] - (main.ipv6? ? 0 : 1)
        more4.times { VMs::IpPool.reserve(host_id, vm_id, nil, false, mac, same_vlan) }
        return unless v6_ready
        have6 = (main.ipv6? ? 1 : 0) + (lead6 ? 1 : 0)
        return if have6 == 0
        (counts[1] - have6).times { VMs::IpPool.reserve_ipv6(host_id, vm_id, nil, same_vlan) }
      end

      def self.new_request(vm : VMs::VM, backup : Backup, host : Host, address : VMs::IpPool::Address, ipv6 : VMs::IpPool::Address?) : HostTypes::RestoreRequest
        source = backup.vm_id.try { |id| VMs::Repo.find?(id) }
        manifest = backup.manifest.try { |text| Manifest.parse(text) } || raise Error.new("backup #{backup.id} has no manifest")
        cross = host.id != backup.host_id
        target = S3Targets.for_host(backup.host_id)
        bridge = Hotdish.db.reader.query_one?("SELECT bridge FROM hosts WHERE id = ?", host.id, as: String?).try(&.presence) || Settings.string("host.bridge")
        extras = VMs::IpPool.addresses_for(vm.id).reject { |entry| entry.id == address.id || entry.id == ipv6.try(&.id) }
        network = VMs::Networking.network_spec(bridge, vm.mac, address, ipv6, extras.reject(&.ipv6?) + extras.select(&.ipv6?))
        request = HostTypes::RestoreRequest.new(HostTypes::RestoreMode::AsNew, backup.vm_name, vm.name, backup.object_prefix, cross ? nil : target, Keys.age_identity, network, vm.vcpus.to_i, vm.ram_mb.to_i64, restore_osinfo(source, manifest, vm.image_id), Settings.string("host.virt_type"), *expected(backup), guest_network: guest_network_for(vm.image_id), wait_for_agent: expects_agent?(source.try(&.id), vm.image_id))
        request = request.copy_with(chain: chain_for(backup, host))
        data_disks = data_disks_for(backup, host)
        data_disks.empty? ? request : request.copy_with(data_disks: data_disks)
      end

      def self.with_urls(request : HostTypes::RestoreRequest, source : HostTypes::S3Target, size_bytes : Int64, reporter : Jobs::Reporter) : HostTypes::RestoreRequest
        earlier = request.chain.sum { |piece| piece.size_bytes + piece.disks.sum(0_i64, &.size_bytes) }
        ttl = S3::Presign.ttl_for(size_bytes + earlier + request.data_disks.sum(0_i64, &.size_bytes))
        urls = S3::Presign.restore_urls(source, request.object_prefix, Naming::RESTORE_OBJECTS + request.data_disks.map(&.object), ttl)
        unless request.chain.empty?
          pieces = request.chain.to_h { |piece| {piece.object_prefix, S3::Presign.url(source, piece.object_prefix + Naming::DISK_OBJECT, ttl)} }
          urls = urls.copy_with(pieces: pieces)
          unless request.data_disks.empty?
            objects = request.chain.to_h do |piece|
              {piece.object_prefix, request.data_disks.to_h { |disk| {Naming.data_disk_object(disk.name), S3::Presign.url(source, piece.object_prefix + Naming.data_disk_object(disk.name), ttl)} }}
            end
            urls = urls.copy_with(piece_objects: objects)
          end
        end
        reporter.log("made download links for the backup, good for #{ttl.total_hours.round.to_i} hours, so the target host never gets the bucket keys")
        request.copy_with(s3: nil, urls: urls)
      end

      def self.redacting(request : HostTypes::RestoreRequest, &)
        yield
      rescue ex : Jobs::Cancelled
        raise ex
      rescue ex
        urls = request.urls
        raise ex unless urls
        message = ex.message.to_s
        clean = Shell.redact(message, urls.secrets)
        raise ex if clean == message
        raise Error.new(clean)
      end

      private def self.host_name?(host_id : Int64) : String?
        Hotdish.db.reader.query_one?("SELECT name FROM hosts WHERE id = ?", host_id, as: String)
      end

      private def self.check_arch(backup : Backup, image_id : Int64?, source_host : String, host : Host) : Nil
        arch = backup_arch(backup, image_id)
        raise ValidationError.new("can't tell which CPU architecture this backup is for, restore it on #{source_host} instead") unless arch
        return if arch == host.arch
        raise ValidationError.new("this backup is of a VM built for #{arch} but #{host.name} runs #{host.arch}, pick a host with the same architecture")
      end

      private def self.backup_arch(backup : Backup, image_id : Int64?) : String?
        from_image = image_id.try { |id| Hotdish.db.reader.query_one?("SELECT arch FROM images WHERE id = ?", id, as: String) }
        return from_image if from_image
        stored = Hotdish.db.reader.query_one?("SELECT arch FROM hosts WHERE id = ?", backup.host_id, as: String?).try(&.presence)
        stored || Hosts.get?(backup.host_id).try(&.arch)
      end

      private def self.on_vlan(host : Host, request : HostTypes::RestoreRequest, vm_id : Int64, reporter : Jobs::Reporter) : HostTypes::RestoreRequest
        network = request.network
        vlan = Hotdish.db.reader.query_one?(
          "SELECT s.vlan FROM ips i JOIN subnets s ON s.id = i.subnet_id WHERE i.vm_id = ? AND i.state IN ('reserved', 'used') ORDER BY i.is_primary DESC, i.id LIMIT 1", vm_id, as: Int64?
        )
        return request unless network && vlan
        reporter.phase("setting up vlan #{vlan} on #{host.name}")
        bridge = VMs::Vlans.ensure_bridge(host, network.bridge, vlan.to_i32)
        reporter.log("vlan #{vlan} goes through bridge #{bridge} on #{host.name}")
        request.copy_with(network: network.copy_with(bridge: bridge))
      end

      def self.run_restore_new(vm_id : Int64?, name : String, backup_id : Int64, main : VMs::IpPool::Address?, ipv6 : VMs::IpPool::Address?, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
        id = vm_id || raise Error.new("#{name} was deleted before the restore started")
        vm = VMs::Repo.find?(id) || raise Error.new("#{name} was deleted before the restore started")
        host = Hosts.get?(vm.host_id) || raise Unavailable.new("the host isn't connected")
        settle_restore_new(id, name, main.try(&.id), host, backup_id, actor, reporter) do
          reporter.check_cancelled!
          raise Unavailable.new("host #{host.name} is offline") unless host.online?
          backup = Store.backup(backup_id) || raise NotFound.new("there's no backup #{backup_id}")
          address = main || raise Error.new("the address reserved for #{name} is gone, start the restore again")
          links_from = host.id != backup.host_id ? S3Targets.for_host(backup.host_id) : nil
          ready = on_vlan(host, new_request(vm, backup, host, address, ipv6), id, reporter)
          ready.network.try { |network| VMs::Networking.prepare_ipv6(host, network, reporter) }
          ready = with_urls(ready, links_from, ready.expected_size_bytes, reporter) if links_from
          redacting(ready) { host.restore(ready, reporter) }
          ready.network.try do |network|
            if network.uses_ipv6? || network.addresses.size > 1
              reporter.phase("locking the vm to its addresses")
              host.set_ip_filter(ready.target_vm_name, network.mac, network.addresses)
            end
            VMs::Repo.find?(id).try { |restored| VMs::Service.finish_extras(host, restored, network, reporter, false) }
          end
        end
      end

      def self.settle_restore_new(vm_id : Int64, name : String, address_id : Int64?, host : Host, backup_id : Int64, actor : Audit::Actor, reporter : Jobs::Reporter, &) : Nil
        yield
        uuid = host.domain(name).try(&.uuid)
        Hotdish.db.writer.exec("UPDATE vms SET status = 'ready', uuid = ?, updated_at = unixepoch() WHERE id = ?", uuid, vm_id)
        address_id.try { |id| VMs::IpPool.mark_used(id) }
        VMs::IpPool.mark_reserved_used(vm_id)
        join_tailscale(host, name, reporter)
        VMs::Limits.reapply(host, vm_id, reporter)
        Audit.record("backup.restored", actor, target: "vm:#{name}", details: {"backup_id" => backup_id.to_s, "mode" => "new"})
      rescue ex
        Hotdish.db.writer.exec("UPDATE vms SET status = 'failed', updated_at = unixepoch() WHERE id = ?", vm_id)
        unless ex.is_a?(Jobs::Cancelled)
          Audit.record("backup.restored", actor, target: "vm:#{name}", details: {"backup_id" => backup_id.to_s, "mode" => "new", "error" => ex.message.to_s}, result: Audit::Result::Failed)
        end
        raise ex
      end

      TAILSCALE_KEY_PATH = "/root/.hotdish-ts-key"

      private def self.join_tailscale(host : Host, name : String, reporter : Jobs::Reporter) : Nil
        key = Tailscale.auth_key_for(name)
        unless key
          reporter.log("no tailscale key configured, the restored VM isn't on the tailnet")
          return
        end
        begin
          host.write_file(name, TAILSCALE_KEY_PATH, key, 0o600)
          result = host.exec(name, ["tailscale", "up", "--auth-key=file:#{TAILSCALE_KEY_PATH}", "--hostname=#{name}"], timeout: 120.seconds)
          reporter.log(result.success? ? "joined the tailnet" : "tailscale up failed with exit #{result.exit_code}")
        ensure
          begin
            host.exec(name, ["rm", "-f", TAILSCALE_KEY_PATH], timeout: 30.seconds)
          rescue ex
            reporter.log("couldn't remove the tailscale key file from #{name}: #{ex.message}")
          end
        end
      rescue ex
        reporter.log("couldn't join the tailnet: #{ex.message}")
      end

      private def self.fresh_mac : String
        loop do
          mac = Mac.random
          return mac unless Hotdish.db.reader.query_one("SELECT COUNT(*) FROM vms WHERE mac = ?", mac, as: Int64) > 0
        end
      end
    end
  end
end
