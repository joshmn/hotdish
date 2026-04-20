require "json"
require "../../host/types"
require "../../jobs/runner"

module Hotdish
  module Web
    module SnapshotsPresenter
      LABELS = {
        "snapshot.create" => "Taking",
        "snapshot.revert" => "Rolling back to this",
        "snapshot.delete" => "Deleting",
      }
      FAILURE_WINDOW = 1.hour
      STATES         = {"running" => "VM was running", "shutoff" => "VM was off", "paused" => "VM was paused"}

      record Busy, job_id : Int64, kind : String, snapshot : String, description : String, percent : Float64?, created_at : Int64 do
        def label : String
          LABELS[kind]
        end

        def percent_done : Float64
          (percent || 0.0).clamp(0.0, 100.0)
        end
      end

      record Row, name : String, snapshot : HostTypes::SnapshotInfo?, busy : Busy?, current : Bool do
        def pending? : Bool
          snapshot.nil?
        end

        def state_text : String
          state = snapshot.try(&.domain_state) || return ""
          STATES[state]? || "VM was #{state.tr("_", " ")}"
        end
      end

      record Failure, job_id : Int64, kind : String, snapshot : String?, error : String, finished_at : Int64 do
        def headline : String
          name = snapshot
          case kind
          when "snapshot.revert"
            name ? "Rolling back to #{name} failed." : "Rolling back failed."
          when "snapshot.delete"
            name ? "Deleting #{name} failed." : "Deleting a snapshot failed."
          else
            "Taking a snapshot failed."
          end
        end
      end

      def self.snapshot_job?(job : Hotdish::Jobs::Job) : Bool
        LABELS.has_key?(job.kind)
      end

      def self.params(job : Hotdish::Jobs::Job) : Hash(String, String)
        parsed = JSON.parse(job.params).as_h?
        return {} of String => String unless parsed
        parsed.each_with_object({} of String => String) do |(key, value), hash|
          value.as_s?.try { |text| hash[key] = text }
        end
      rescue JSON::ParseException
        {} of String => String
      end

      def self.busy(job : Hotdish::Jobs::Job?) : Busy?
        return unless job && !job.finished? && snapshot_job?(job)
        values = params(job)
        name = values["snapshot"]? || return
        Busy.new(job.id, job.kind, name, values["description"]? || "", job.percent, job.created_at)
      end

      def self.rows(snapshots : Array(HostTypes::SnapshotInfo), job : Hotdish::Jobs::Job?) : Array(Row)
        active = busy(job)
        newest = snapshots.last?.try(&.name)
        rows = snapshots.map do |snapshot|
          Row.new(snapshot.name, snapshot, active.try { |item| item.snapshot == snapshot.name ? item : nil }, snapshot.name == newest)
        end
        if active && active.kind == "snapshot.create" && snapshots.none? { |snapshot| snapshot.name == active.snapshot }
          rows << Row.new(active.snapshot, nil, active, false)
        end
        rows
      end

      def self.failure(vm_id : Int64, now : Time = Time.utc) : Failure?
        job = Hotdish.db.reader.query_one?(
          "SELECT #{Hotdish::Jobs::Job::COLUMNS} FROM jobs WHERE vm_id = ? AND kind LIKE 'snapshot.%' ORDER BY id DESC LIMIT 1", vm_id
        ) { |rs| Hotdish::Jobs::Job.from_rs(rs) }
        return unless job && job.status == "failed"
        finished = job.finished_at || return
        return if finished < (now - FAILURE_WINDOW).to_unix
        Failure.new(job.id, job.kind, params(job)["snapshot"]?, job.error || "", finished)
      end
    end
  end
end
