require "./remote"
require "./protocol"
require "./remote_host"
require "./hooks"

module Hotdish
  module Remote
    class EventApplier
      ALERT_RULES  = Set{"host_disk", "host_ram", "libvirtd_down", "mdraid_degraded", "backup_failed"}
      JOB_KINDS    = Set{"backup", "drill", "prune", "restore", "db_backup"}
      AUDIT_ACTION = /\A(backup|drill|upgrade|host)\.[a-z_]{1,40}\z/
      RETENTION    = 30 * 86400
      FIELD_LIMIT  = 4096
      LOG_LIMIT    = 512 * 1024

      getter hours = Set(Int64).new

      def initialize(@host_id : Int64, @host_name : String, @remote : RemoteHost? = nil)
      end

      def self.purge(now : Int64 = Remote.now) : Int32
        Hotdish.db.writer.exec("DELETE FROM remote_applied_events WHERE applied_at < ?", now - RETENTION).rows_affected.to_i32
      end

      def self.forget_host(host_id : Int64) : Nil
        Hotdish.db.writer.exec("DELETE FROM remote_applied_events WHERE host_id = ?", host_id)
      end

      def applied?(seq : Int64) : Bool
        Hotdish.db.reader.query_one?("SELECT 1 FROM remote_applied_events WHERE host_id = ? AND seq = ?", @host_id, seq, as: Int32) == 1
      end

      private def mark(seq : Int64) : Nil
        return if seq <= 0
        Hotdish.db.writer.exec("INSERT OR IGNORE INTO remote_applied_events (host_id, seq, applied_at) VALUES (?, ?, ?)", @host_id, seq, Remote.now)
      end

      def apply(event : Protocol::Event) : Nil
        return if event.seq > 0 && applied?(event.seq)
        case event.kind
        when "audit"
          audit(event)
          return
        when "job"    then job(event)
        when "alert"  then alert(event)
        when "metric" then metric(event)
        else
          Log.debug { "ignoring a #{event.kind} event from #{@host_name}, the panel has no use for it" }
        end
        mark(event.seq)
      end

      def flush_hours : Nil
        current = Remote.now // 3600 * 3600
        done = @hours.select { |hour| hour < current }
        done.each do |hour|
          Hooks.rollup_hour.call(hour)
          @hours.delete(hour)
        end
      end

      private def own_vm?(name : String) : Bool
        Hotdish.db.reader.query_one?("SELECT 1 FROM vms WHERE name = ? AND host_id = ?", name, @host_id, as: Int32) == 1
      end

      private def own_subject(subject : String) : String
        if subject.starts_with?("vm:") && own_vm?(subject.lchop("vm:"))
          subject
        else
          "host:#{@host_name}"
        end
      end

      private def own_target(target : String?) : String
        return "host:#{@host_name}" unless target
        if target == "host:#{@host_name}" || (target.starts_with?("vm:") && own_vm?(target.lchop("vm:")))
          target
        else
          "host:#{@host_name}"
        end
      end

      private def job(event : Protocol::Event) : Nil
        payload = Protocol::JobEvent.from_json(event.payload.to_json)
        job_id = payload.job_id
        if job_id
          return if @remote.try(&.apply_job_event(payload))
          return unless job_id > 0 && owned?(job_id)
          case payload.op
          when "log"
            payload.line.try { |line| Jobs::DatabaseReporter.new(job_id).log(line[0, FIELD_LIMIT]) }
          when "progress"
            payload.progress.try { |progress| Jobs::DatabaseReporter.new(job_id).progress(progress) }
          when "status"
            finish_job(job_id, payload)
          end
        elsif payload.op == "status"
          record_agent_job(event, payload)
        end
      end

      private def owned?(job_id : Int64) : Bool
        Hotdish.db.reader.query_one?("SELECT 1 FROM jobs WHERE id = ? AND host_id = ?", job_id, @host_id, as: Int32) == 1
      end

      private def finish_job(job_id : Int64, payload : Protocol::JobEvent) : Nil
        status = payload.status
        return unless status && status.in?("succeeded", "failed", "cancelled")
        if Jobs::Resume.holding?(job_id)
          Log.debug { "job #{job_id} is being picked back up, so its result is left to that" }
          return
        end
        payload.log.try do |log|
          trimmed = log.size > LOG_LIMIT ? log[-LOG_LIMIT..] : log
          Hotdish.db.writer.exec("UPDATE jobs SET log = ? WHERE id = ? AND length(log) < length(?)", trimmed, job_id, trimmed)
        end
        Jobs.finish(job_id, status, payload.error.try { |error| error[0, FIELD_LIMIT] })
        Hooks.agent_job.call(@host_id, job_id, payload) if payload.result
      end

      private def record_agent_job(event : Protocol::Event, payload : Protocol::JobEvent) : Nil
        status = payload.status
        kind = payload.kind
        return unless status && kind && status.in?("succeeded", "failed", "cancelled") && JOB_KINDS.includes?(kind)
        ref = (payload.ref || "seq-#{event.seq}")[0, 64]
        command_id = "agent:#{@host_id}:#{ref}"
        vm_name = payload.vm_name
        vm_id = vm_name.try { |name| Hotdish.db.reader.query_one?("SELECT id FROM vms WHERE name = ? AND host_id = ?", name, @host_id, as: Int64) }
        vm_name = nil unless vm_id
        log = (payload.log || "")
        log = log[-LOG_LIMIT..] if log.size > LOG_LIMIT
        started = payload.started_at || Remote.now
        subject = Jobs::Subject.derive(@host_id, vm_id, vm_name)
        result = Hotdish.db.writer.exec(<<-SQL, @host_id, vm_id, vm_name, kind, status, payload.error.try { |error| error[0, FIELD_LIMIT] }, log, command_id, "agent:#{@host_name}", started, payload.finished_at || Remote.now, subject.type, subject.id, subject.label)
          INSERT OR IGNORE INTO jobs (host_id, vm_id, vm_name, kind, status, params, error, log, command_id, actor, started_at, finished_at, subject_type, subject_id, subject_label)
          VALUES (?, ?, ?, ?, ?, '{}', ?, ?, ?, ?, ?, ?, ?, ?, ?)
          SQL
        return unless result.rows_affected == 1
        Hooks.agent_job.call(@host_id, result.last_insert_id, payload)
      end

      private def alert(event : Protocol::Event) : Nil
        payload = Protocol::AlertEvent.from_json(event.payload.to_json)
        return unless ALERT_RULES.includes?(payload.rule_key)
        subject = own_subject(payload.subject)
        case payload.op
        when "fire"    then Monitoring::Alerts.fire(payload.rule_key, subject, payload.message[0, FIELD_LIMIT], @host_id)
        when "resolve" then Monitoring::Alerts.resolve(payload.rule_key, subject, host_id: @host_id)
        end
      end

      private def audit(event : Protocol::Event) : Nil
        payload = Protocol::AuditEvent.from_json(event.payload.to_json)
        unless AUDIT_ACTION.matches?(payload.action)
          Log.warn { "dropping audit action #{payload.action[0, 60].inspect} from #{@host_name}, agents can't send that one" }
          mark(event.seq)
          return
        end
        action = "agent.#{payload.action}"
        target = own_target(payload.target)
        actor = "agent:#{@host_name}/#{payload.actor[0, 64]}"
        result = payload.result == "failed" ? "failed" : "ok"
        details = payload.details.first(16).to_h.transform_values { |value| value[0, 512] }.transform_keys { |key| key[0, 64] }
        details_json = details.to_json
        ts = Remote.now
        Hotdish.db.transaction do |conn|
          next if event.seq > 0 && conn.exec("INSERT OR IGNORE INTO remote_applied_events (host_id, seq, applied_at) VALUES (?, ?, ?)", @host_id, event.seq, ts).rows_affected == 0
          previous = conn.query_one?("SELECT hash FROM audit_log ORDER BY id DESC LIMIT 1", as: String) || Audit::GENESIS
          hash = Audit.row_hash(previous, ts, actor, nil, nil, action, target, details_json, result)
          conn.exec(<<-SQL, ts, actor, nil, nil, action, target, details_json, result, previous, hash)
            INSERT INTO audit_log (ts, actor, token_name, source_ip, action, target, details, result, prev_hash, hash)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            SQL
        end
      end

      private def metric(event : Protocol::Event) : Nil
        shape = event.payload["shape"]?.try(&.as_s?)
        if shape == "minute"
          minute(Protocol::MetricMinute.from_json(event.payload.to_json))
        else
          live = Protocol::MetricLive.from_json(event.payload.to_json)
          @remote.try(&.update_live(live))
        end
      end

      private def minute(payload : Protocol::MetricMinute) : Nil
        Hotdish.db.transaction do |conn|
          payload.series.each do |subject, metrics|
            next unless subject == "host" || (subject.starts_with?("vm:") && own_vm?(subject.lchop("vm:")))
            metrics.each do |metric, value|
              conn.exec("INSERT OR IGNORE INTO metrics_1m (host_id, subject, metric, ts, avg, max) VALUES (?, ?, ?, ?, ?, ?)", @host_id, subject, metric[0, 32], payload.ts, value.avg, value.max)
            end
          end
        end
        @hours << payload.ts // 3600 * 3600
      end
    end
  end
end
