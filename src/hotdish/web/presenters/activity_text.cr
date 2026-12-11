require "json"
require "../helpers"
require "./job_text"

module Hotdish
  module Web
    module Presenters
      module ActivityText
        extend Helpers

        RETRY_WINDOW = 6_i64 * 3600
        REASON_LIMIT = 60

        record BackupFact, job_id : Int64, vm_id : Int64?, kind : String, status : String, size_bytes : Int64?, started_at : Int64

        def self.backup_facts(job_ids : Array(Int64)) : Hash(Int64, BackupFact)
          found = {} of Int64 => BackupFact
          return found if job_ids.empty?
          marks = job_ids.map { "?" }.join(", ")
          args = job_ids.map { |id| id.as(DB::Any) }
          Hotdish.db.reader.query_each("SELECT job_id, vm_id, kind, status, size_bytes, started_at FROM backups WHERE job_id IN (#{marks})", args: args) do |rs|
            fact = BackupFact.new(rs.read(Int64), rs.read(Int64?), rs.read(String), rs.read(String), rs.read(Int64?), rs.read(Int64))
            found[fact.job_id] = fact
          end
          found
        end

        def self.retried_at(vm_id : Int64?, failed_at : Int64) : Int64?
          return unless vm_id
          Hotdish.db.reader.query_one?(<<-SQL, vm_id, failed_at, failed_at + RETRY_WINDOW, as: Int64)
            SELECT started_at FROM backups
            WHERE vm_id = ? AND status IN ('succeeded', 'pruned') AND started_at > ? AND started_at <= ?
            ORDER BY started_at LIMIT 1
            SQL
        end

        def self.reason(error : String?) : String?
          line = error.try(&.lines.first?.try(&.strip)) || ""
          return if line.empty?
          sentence = line.split(/(?<=[.!?])\s/, 2).first.rstrip('.')
          return if sentence.empty?
          sentence = "#{sentence[0, REASON_LIMIT].rstrip}..." if sentence.size > REASON_LIMIT
          sentence[0].upcase + sentence[1..]
        end

        def self.took(seconds : Int64) : String
          return "#{seconds} s" if seconds < 60
          minutes = (seconds / 60.0).round.to_i64
          return "#{minutes} min" if minutes < 60
          rest = minutes % 60
          rest.zero? ? "#{minutes // 60} h" : "#{minutes // 60} h #{rest} min"
        end

        def self.clock(ts : Int64) : String
          Time.unix(ts).to_local.to_s("%H:%M")
        end

        def self.snapshot_name(job : Hotdish::Jobs::Job) : String?
          JSON.parse(job.params).as_h?.try(&.["snapshot"]?.try(&.as_s?)).presence
        rescue JSON::ParseException
          nil
        end

        def self.job_text(job : Hotdish::Jobs::Job, fact : BackupFact? = nil) : String
          label = JobText.label(job.kind)
          case job.kind
          when "backup"
            backup_text(job, fact)
          when "snapshot.create"
            name = snapshot_name(job)
            if job.status == "failed"
              failed_text(name ? "Snapshot #{name}" : "Snapshot", job.error)
            elsif job.status == "succeeded"
              name ? "Snapshot #{name}" : "Snapshot taken"
            else
              name ? "Taking snapshot #{name}" : label
            end
          else
            job.status == "failed" ? failed_text(label, job.error) : label
          end
        end

        def self.backup_text(job : Hotdish::Jobs::Job, fact : BackupFact?) : String
          case job.status
          when "succeeded"
            size = fact.try(&.size_bytes) || job.bytes_total
            span = job.started_at.try { |started| job.finished_at.try { |finished| finished - started } }
            text = "Backup finished"
            text += ", #{bytes(size)}" if size && size > 0
            text += " in #{took(span)}" if span && span >= 0
            text
          when "failed"
            started = fact.try(&.started_at) || job.started_at || job.created_at
            if fact.try(&.kind) == "scheduled" && (again = retried_at(fact.try(&.vm_id) || job.vm_id, started))
              "Backup failed, retried at #{clock(again)} and worked"
            else
              failed_text("Backup", job.error)
            end
          else
            JobText.label(job.kind)
          end
        end

        def self.failed_text(label : String, error : String?) : String
          why = reason(error)
          why ? "#{label} failed: #{why}" : "#{label} failed"
        end
      end
    end
  end
end
