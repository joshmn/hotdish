require "json"
require "uri"
require "../../host/types"
require "../../jobs/runner"
require "../../snapshots/policy"
require "../../snapshots/due"
require "../../snapshots/store"

module Hotdish
  module Web
    module Presenters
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

        record ScheduleView,
          schedule : Hotdish::Snapshots::Schedule,
          defaults : Hotdish::Snapshots::Schedule,
          override : Hotdish::Snapshots::Override,
          next_at : Int64?,
          last_run : Hotdish::Snapshots::Store::LastRun? do
          def custom? : Bool
            !override.empty?
          end
        end

        record Row, name : String, snapshot : HostTypes::SnapshotInfo?, busy : Busy?, current : Bool, automatic : Bool = false do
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

        def self.rows(snapshots : Array(HostTypes::SnapshotInfo), job : Hotdish::Jobs::Job?, autos : Set(String) = Set(String).new) : Array(Row)
          active = busy(job)
          newest = snapshots.last?.try(&.name)
          rows = snapshots.map do |snapshot|
            Row.new(snapshot.name, snapshot, active.try { |item| item.snapshot == snapshot.name ? item : nil }, snapshot.name == newest, autos.includes?(snapshot.name))
          end
          if active && active.kind == "snapshot.create" && snapshots.none? { |snapshot| snapshot.name == active.snapshot }
            rows << Row.new(active.snapshot, nil, active, false)
          end
          rows
        end

        def self.takers(vm_id : Int64) : Hash(String, String)
          found = {} of String => String
          Hotdish.db.reader.query("SELECT params, actor FROM jobs WHERE vm_id = ? AND kind = 'snapshot.create' ORDER BY id DESC LIMIT 200", vm_id) do |rs|
            rs.each do
              params = rs.read(String)
              actor = rs.read(String)
              name = (JSON.parse(params)["snapshot"]?.try(&.as_s?) rescue nil)
              found[name] ||= actor if name
            end
          end
          found
        end

        MINUTES = (0..55).step(5).to_a

        def self.minutes(current : String?) : Array(Int32)
          value = current.try(&.to_i?)
          return MINUTES unless value && (0..59).includes?(value) && !MINUTES.includes?(value)
          (MINUTES + [value]).sort
        end

        def self.schedule_path(vm_name : String) : String
          "/vms/#{URI.encode_path_segment(vm_name)}/snapshot-schedule"
        end

        def self.schedule_view(vm_id : Int64, now : Time = Time.local) : ScheduleView
          defaults = Hotdish::Snapshots::Policy.defaults
          override = Hotdish::Snapshots::Policy.override(vm_id)
          schedule = override.apply(defaults)
          ScheduleView.new(schedule, defaults, override, Hotdish::Snapshots::Due.next_slot(schedule, now).try(&.to_unix), Hotdish::Snapshots::Store.last_run(vm_id))
        end

        def self.last_run_text(run : Hotdish::Snapshots::Store::LastRun) : String
          case run.status
          when "running"
            "Taking an automatic snapshot."
          when "succeeded"
            "The last automatic snapshot, #{run.snapshot}, succeeded."
          when "skipped"
            "Skipped the last automatic snapshot because #{run.reason}."
          else
            reason = run.reason
            reason ? "The last automatic snapshot failed: #{reason.rstrip('.')}." : "The last automatic snapshot failed."
          end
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
end
