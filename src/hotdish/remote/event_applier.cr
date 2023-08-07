require "./remote"
require "./protocol"
require "./remote_host"
require "./hooks"

module Hotdish
  module Remote
    class EventApplier
      getter hours = Set(Int64).new

      def initialize(@host_id : Int64, @host_name : String, @remote : RemoteHost? = nil)
      end

      def apply(event : Protocol::Event) : Nil
        case event.kind
        when "job"    then job(event)
        when "alert"  then alert(event)
        when "audit"  then audit(event)
        when "metric" then metric(event)
        else
          Log.debug { "ignoring a #{event.kind} event from #{@host_name}, the panel has no use for it" }
        end
      end

      def flush_hours : Nil
        current = Remote.now // 3600 * 3600
        done = @hours.select { |hour| hour < current }
        done.each do |hour|
          Hooks.rollup_hour(hour)
          @hours.delete(hour)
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
            payload.line.try { |line| Jobs::DatabaseReporter.new(job_id).log(line) }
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
        payload.log.try do |log|
          Hotdish.db.writer.exec("UPDATE jobs SET log = ? WHERE id = ? AND length(log) < length(?)", log, job_id, log)
        end
        Jobs.finish(job_id, status, payload.error)
      end

      private def record_agent_job(event : Protocol::Event, payload : Protocol::JobEvent) : Nil
        status = payload.status
        kind = payload.kind
        return unless status && kind && status.in?("succeeded", "failed", "cancelled")
        ref = payload.ref || "seq-#{event.seq}"
        command_id = "agent:#{@host_id}:#{ref}"
        vm_id = payload.vm_name.try { |vm| Hotdish.db.reader.query_one?("SELECT id FROM vms WHERE name = ?", vm, as: Int64) }
        started = payload.started_at || Remote.now
        result = Hotdish.db.writer.exec(<<-SQL, @host_id, vm_id, payload.vm_name, kind, status, payload.error, payload.log || "", command_id, "agent:#{@host_name}", started, payload.finished_at || Remote.now)
          INSERT OR IGNORE INTO jobs (host_id, vm_id, vm_name, kind, status, params, error, log, command_id, actor, started_at, finished_at)
          VALUES (?, ?, ?, ?, ?, '{}', ?, ?, ?, ?, ?, ?)
          SQL
        return unless result.rows_affected == 1
        Hooks.agent_job.call(@host_id, result.last_insert_id, payload)
      end

      private def alert(event : Protocol::Event) : Nil
        payload = Protocol::AlertEvent.from_json(event.payload.to_json)
        case payload.op
        when "fire"    then Monitoring::Alerts.fire(payload.rule_key, payload.subject, payload.message, @host_id)
        when "resolve" then Monitoring::Alerts.resolve(payload.rule_key, payload.subject)
        end
      end

      private def audit(event : Protocol::Event) : Nil
        payload = Protocol::AuditEvent.from_json(event.payload.to_json)
        result = payload.result == "failed" ? Audit::Result::Failed : Audit::Result::Ok
        Audit.record(payload.action, Audit::Actor.new("agent:#{@host_name}/#{payload.actor}"), target: payload.target, details: payload.details, result: result)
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
            metrics.each do |metric, value|
              conn.exec("INSERT OR IGNORE INTO metrics_1m (host_id, subject, metric, ts, avg, max) VALUES (?, ?, ?, ?, ?, ?)", @host_id, subject, metric, payload.ts, value.avg, value.max)
            end
          end
        end
        @hours << payload.ts // 3600 * 3600
      end
    end
  end
end
