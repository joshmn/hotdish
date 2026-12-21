require "json"
require "./backups"
require "./store"
require "./naming"
require "./manifest"
require "./pruner"
require "./s3_targets"
require "../remote/hooks"
require "../remote/agent_config"

module Hotdish
  module Backups
    module AgentJobs
      Log = ::Log.for("backups.agent_jobs")

      MAX_AGE         = 30 * 86_400
      MAX_MANIFEST    = 256 * 1024
      MAX_ERROR       = 2000
      SHA256          = /\A[0-9a-f]{64}\z/
      PREFIX_TAIL     = /\A#{Naming::TIMESTAMP_PATTERN}-\d+\/\z/
      ORIGIN_PATTERN  = "agent:%d:%%"
      DEFAULT_ALERT   = "backup_failed"
      DRILL_ALERT     = "drill_failed"
      DRILL_STATUSES  = {"succeeded" => "passed", "failed" => "failed"}
      BACKUP_STATUSES = {"failed" => "failed", "cancelled" => "cancelled"}

      def self.install : Nil
        Remote::Hooks.agent_job = ->(host_id : Int64, job_row : Int64, event : Remote::Protocol::JobEvent) do
          record(host_id, job_row, event)
          nil
        end
      end

      def self.record(host_id : Int64, job_row : Int64, event : Remote::Protocol::JobEvent, now : Int64 = Time.utc.to_unix) : Nil
        job = Jobs.find(job_row)
        unless job && job.host_id == host_id
          Log.warn { "ignored a result for job #{job_row}, host #{host_id} doesn't own that job" }
          return
        end
        case job.kind
        when "backup"    then record_backup(host_id, job, event, now)
        when "drill"     then record_drill(host_id, job, event, now)
        when "prune"     then record_prune(host_id, job, event)
        when "db_backup" then Log.info { "ignored a database backup result from host #{host_id}, the panel is the only one that backs up its database" }
        else
          Log.warn { "ignored a #{job.kind} result for job #{job_row}, the panel doesn't take those from agents" }
        end
      rescue ex
        Log.error(exception: ex) { "couldn't record the result of job #{job_row}" }
      end

      def self.prefix_ok?(prefix : String, host_id : Int64, vm_name : String) : Bool
        return false unless Naming.valid_prefix?(prefix)
        expected = "#{S3.join(base_prefix(host_id), vm_name)}/"
        return false unless prefix.starts_with?(expected)
        prefix[expected.size..].matches?(PREFIX_TAIL)
      end

      def self.base_prefix(host_id : Int64) : String
        S3Targets.for_host?(host_id).try(&.prefix) || S3.normalize_prefix(Settings.string("s3.prefix"))
      end

      private def self.record_backup(host_id : Int64, job : Jobs::Job, event : Remote::Protocol::JobEvent, now : Int64) : Nil
        status = event.status || return
        if existing = Store.backup_for_job(job.id)
          late_result(existing, job, event)
          return
        end
        return unless agent_originated?(host_id, job.id)
        vm_id = job.vm_id
        vm_name = job.vm_name
        unless vm_id && vm_name
          Log.warn { "ignored a backup result from host #{host_id}, it doesn't name a VM on that host" }
          return
        end
        started = clamp_time(event.started_at, now, now)
        finished = clamp_time(event.finished_at, now, started, started)
        if status == "succeeded"
          result = parse_result(event, host_id, vm_name, vm_id: vm_id)
          unless result
            Store.insert_agent_backup(host_id, vm_id, vm_name, job.id, "failed", "", nil, "the panel rejected the agent's result for this backup", started, finished)
            fail_alert(host_id, vm_name, "the panel rejected the agent's result for the backup of #{vm_name}, it didn't check out")
            return
          end
          id = Store.insert_agent_backup(host_id, vm_id, vm_name, job.id, "succeeded", result.object_prefix, result, nil, started, finished)
          return unless id
          unless Store.link(id)
            fail_alert(host_id, vm_name, "the backup of #{vm_name} taken by its host builds on an earlier backup the panel doesn't have, so it can't be restored")
            return
          end
          Jobs.set_subject(job.id, Jobs::Subject.backup(id, vm_name, started))
          succeeded(id, vm_id, vm_name, host_id, job.id, agent_actor(host_id))
        else
          mapped = BACKUP_STATUSES[status]? || return
          error = (event.error || mapped).strip[0, MAX_ERROR]
          id = Store.insert_agent_backup(host_id, vm_id, vm_name, job.id, mapped, "", nil, error, started, finished)
          return unless id
          Jobs.set_subject(job.id, Jobs::Subject.backup(id, vm_name, started))
          fail_alert(host_id, vm_name, "the backup of #{vm_name} failed on its host: #{error}") if mapped == "failed"
        end
      end

      private def self.late_result(existing : Backup, job : Jobs::Job, event : Remote::Protocol::JobEvent) : Nil
        return unless event.status == "succeeded"
        return if existing.status == "succeeded" || existing.status == "pruned"
        vm_name = existing.vm_name
        result = parse_result(event, existing.host_id, vm_name, existing.object_prefix)
        return unless result
        return unless Store.apply_late_result(existing.id, result)
        vm_id = existing.vm_id || return
        Log.info { "backup #{existing.id} of #{vm_name} finished after the panel had given up on it, recorded it as a success" }
        succeeded(existing.id, vm_id, vm_name, existing.host_id, job.id, job.audit_actor)
      end

      private def self.agent_actor(host_id : Int64) : Audit::Actor
        Audit::Actor.new("agent:#{host_id}")
      end

      private def self.succeeded(backup_id : Int64, vm_id : Int64, vm_name : String, host_id : Int64, job_id : Int64, actor : Audit::Actor) : Nil
        backup = Store.backup(backup_id)
        Audit.record("backup.complete", actor, target: "vm:#{vm_name}", details: {"backup_id" => backup_id.to_s, "size_bytes" => backup.try(&.size_bytes).to_s, "sha256" => backup.try(&.sha256).to_s, "job_id" => job_id.to_s})
        if warning = Copies.warning(backup_id)
          fail_alert(host_id, vm_name, warning)
        else
          Monitoring::Alerts.resolve(DEFAULT_ALERT, "vm:#{vm_name}")
        end
        spawn(name: "backups-agent-prune") do
          Pruner.run(vm_id, vm_name, Jobs::MemoryReporter.new)
        rescue ex
          Log.error(exception: ex) { "couldn't prune after the agent's backup of #{vm_name}" }
        end
      end

      private def self.fail_alert(host_id : Int64, vm_name : String, message : String) : Nil
        Monitoring::Alerts.fire(DEFAULT_ALERT, "vm:#{vm_name}", message, host_id)
      end

      private def self.parse_result(event : Remote::Protocol::JobEvent, host_id : Int64, vm_name : String, expected_prefix : String? = nil, vm_id : Int64? = nil) : HostTypes::BackupResult?
        raw = event.result || return nil
        result = HostTypes::BackupResult.from_json(raw.to_json)
        if expected_prefix
          return reject(host_id, vm_name, "the prefix doesn't match what the panel recorded") unless result.object_prefix == expected_prefix
        else
          if vm_id && !result.copies.empty?
            ids = result.copies.map(&.id).sort
            return reject(host_id, vm_name, "unexpected destinations") unless ids == Destinations.selected(vm_id) && result.copies.any?(&.success)
            base = ids.includes?(0_i64) ? base_prefix(host_id) : ""
            expected = "#{S3.join(base, vm_name)}/"
            return reject(host_id, vm_name, "unexpected backup path") unless result.object_prefix.starts_with?(expected) && result.object_prefix[expected.size..].matches?(PREFIX_TAIL)
          else
            return reject(host_id, vm_name, "the prefix #{result.object_prefix.inspect} isn't one of this VM's backup prefixes") unless prefix_ok?(result.object_prefix, host_id, vm_name)
          end
        end
        return reject(host_id, vm_name, "the checksum is missing or malformed") unless SHA256.matches?(result.sha256)
        return reject(host_id, vm_name, "the size is missing or zero") unless result.size_bytes > 0
        return reject(host_id, vm_name, "the manifest is too large") if result.manifest.bytesize > MAX_MANIFEST
        manifest = Manifest.parse(result.manifest)
        return reject(host_id, vm_name, "the manifest doesn't match the checksum or size") unless manifest.sha256 == result.sha256 && manifest.size_bytes == result.size_bytes
        return reject(host_id, vm_name, "the manifest has no disk sizes") unless manifest.source_disk_virtual_size > 0 && manifest.source_disk_bytes > 0
        return reject(host_id, vm_name, "the manifest's list of earlier backups doesn't add up") unless manifest.chain_ok?(result.object_prefix)
        result
      rescue JSON::ParseException | JSON::SerializableError | Error
        reject(host_id, vm_name, "the result couldn't be parsed")
      end

      private def self.reject(host_id : Int64, vm_name : String, why : String) : Nil
        Log.warn { "rejected the backup result for #{vm_name} from host #{host_id}: #{why}" }
        nil
      end

      private def self.record_drill(host_id : Int64, job : Jobs::Job, event : Remote::Protocol::JobEvent, now : Int64) : Nil
        status = event.status || return
        if existing = Store.drill_for_job(job.id)
          return unless event.result && status == "succeeded" && existing.status != "passed"
          Store.finish_drill(existing.id, "passed", nil)
          job.vm_name.try { |vm_name| drill_passed(existing.id, vm_name, job.audit_actor) }
          return
        end
        return unless agent_originated?(host_id, job.id)
        vm_id = job.vm_id || return
        vm_name = job.vm_name || return
        mapped = DRILL_STATUSES[status]? || return
        started = clamp_time(event.started_at, now, now)
        finished = clamp_time(event.finished_at, now, started, started)
        error = mapped == "failed" ? (event.error || "failed").strip[0, MAX_ERROR] : nil
        backup_id = drilled_backup(event, host_id, vm_id, vm_name)
        id = Store.insert_agent_drill(vm_id, backup_id, job.id, mapped, error, started, finished)
        return unless id
        backup_id.try { |known| Store.backup(known) }.try { |row| Jobs.set_subject(job.id, Jobs::Subject.backup(row.id, row.vm_name, row.started_at)) }
        if mapped == "passed"
          drill_passed(id, vm_name, agent_actor(host_id))
        else
          Audit.record("backup.drill_result", agent_actor(host_id), target: "vm:#{vm_name}", details: {"drill_id" => id.to_s, "result" => mapped}, result: Audit::Result::Failed)
          Monitoring::Alerts.fire(DRILL_ALERT, "vm:#{vm_name}", "the restore drill of #{vm_name} failed: #{error}", host_id)
        end
      end

      private def self.drill_passed(drill_id : Int64, vm_name : String, actor : Audit::Actor) : Nil
        Audit.record("backup.drill_result", actor, target: "vm:#{vm_name}", details: {"drill_id" => drill_id.to_s, "result" => "passed"})
        Monitoring::Alerts.resolve(DRILL_ALERT, "vm:#{vm_name}")
        Monitoring::Alerts.resolve("drill_overdue", "vm:#{vm_name}")
      end

      private def self.drilled_backup(event : Remote::Protocol::JobEvent, host_id : Int64, vm_id : Int64, vm_name : String) : Int64?
        prefix = event.result.try(&.["object_prefix"]?).try(&.as_s?) || return nil
        return nil unless prefix_ok?(prefix, host_id, vm_name)
        backup = Store.backup_for_prefix(prefix)
        backup.try { |row| row.vm_id == vm_id ? row.id : nil }
      end

      private def self.record_prune(host_id : Int64, job : Jobs::Job, event : Remote::Protocol::JobEvent) : Nil
        return unless event.status == "succeeded"
        return unless agent_originated?(host_id, job.id)
        vm_name = job.vm_name || return
        job.vm_id || return
        list = event.result.try(&.["pruned"]?).try(&.as_a?) || return
        list.each do |entry|
          prefix = entry.as_s? || next
          next unless prefix_ok?(prefix, host_id, vm_name)
          backup = Store.backup_for_prefix(prefix) || next
          next unless backup.host_id == host_id && backup.vm_id == job.vm_id
          Store.mark_pruned(backup.id)
        end
      end

      private def self.agent_originated?(host_id : Int64, job_id : Int64) : Bool
        Hotdish.db.reader.query_one?("SELECT 1 FROM jobs WHERE id = ? AND host_id = ? AND command_id LIKE ?", job_id, host_id, ORIGIN_PATTERN % host_id, as: Int32) == 1
      end

      private def self.clamp_time(value : Int64?, now : Int64, fallback : Int64, lower : Int64? = nil) : Int64
        stamped = value || fallback
        floor = lower || (now - MAX_AGE)
        stamped.clamp(floor, {now, floor}.max)
      end
    end
  end
end
