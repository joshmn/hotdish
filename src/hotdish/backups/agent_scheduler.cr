require "json"
require "./backups"
require "./due"
require "./schedule"
require "./naming"
require "./hooks"
require "./local_pipeline"
require "./checkpoints"
require "../remote/agent_config"
require "../remote/agent/event_store"
require "../remote/agent/reporter"

module Hotdish
  module Backups
    class AgentScheduler
      Log = ::Log.for("backups.agent_scheduler")

      RUNS_KEY     = "agent_backup_runs"
      SEQUENCE_KEY = "agent_backup_seq"
      KEEP_RUNS    = 12

      record StoredRun, started_at : Int64, finished_at : Int64?, status : String, ref : String? = nil do
        include JSON::Serializable
      end

      alias Runner = Proc(HostTypes::BackupRequest, Jobs::Reporter, HostTypes::BackupResult)
      alias Reporters = Proc(String, String?, Remote::Agent::JobReporter)

      def self.start(database : Database, client) : Nil
        Hooks.alert = ->(rule_key : String, subject : String, message : String) { client.emit("alert", Remote::Protocol::AlertEvent.new("fire", rule_key, subject, message)); nil }
        scheduler = new(
          database,
          -> : Remote::AgentConfig? { client.configs.load },
          -> { client.watch.connected? },
          -> { client.watch.last_connected },
          ->(kind : String, vm_name : String?) { Remote::Agent::JobReporter.new(nil, kind, vm_name, ->(event : Remote::Protocol::JobEvent) { client.emit_live("job", event) }, ->(event : Remote::Protocol::JobEvent) { client.emit("job", event); nil }) })
        scheduler.recover
        Runtime.every(1.minute, "backups-agent-scheduler") { scheduler.tick }
      end

      def self.period(schedule : Schedule) : Time::Span
        (schedule.weekly? ? 7 : 1).days
      end

      def self.due?(schedule : Schedule, now : Time, unreachable_for : Time::Span, runs : Array(Due::Run)) : Bool
        return false if schedule.off?
        return false unless unreachable_for > period(schedule)
        Due.due?(schedule, now, runs)
      end

      def self.to_schedule(entry : Remote::AgentSchedule) : Schedule
        Schedule.new(0_i64, entry.frequency, entry.hour, entry.weekday, entry.keep_daily, entry.keep_weekly, entry.drill_interval_days)
      end

      property runner : Runner = ->(request : HostTypes::BackupRequest, reporter : Jobs::Reporter) { LocalPipeline.backup(request, reporter) }

      def initialize(@db : Database, @config : Proc(Remote::AgentConfig?), @connected : Proc(Bool), @last_connected : Proc(Int64), @reporters : Reporters)
        @running = false
        @runs_lock = Mutex.new
      end

      def recover : Nil
        runs = load_runs
        changed = false
        runs.each do |vm_name, list|
          list.map! do |run|
            next run unless run.status == "running"
            changed = true
            settle_interrupted(vm_name, run)
            StoredRun.new(run.started_at, run.finished_at || Remote.now, "failed", run.ref)
          end
        end
        save_runs(runs) if changed
      end

      private def settle_interrupted(vm_name : String, run : StoredRun) : Nil
        ref = run.ref || return
        reporter = @reporters.call("backup", vm_name)
        reporter.ref = ref
        reporter.started_at = run.started_at
        reporter.log("the agent stopped in the middle of this backup, so it didn't finish")
        reporter.finish("failed", "the agent stopped in the middle of this backup")
      end

      def tick(now : Time = Time.local) : Int32
        return 0 if @running
        return 0 if @connected.call
        config = @config.call || return 0
        available = config.destinations.to_h { |target| {target.id, target} }
        return 0 if config.age_recipient.empty?
        unreachable = (now.to_unix - @last_connected.call).seconds
        due = config.schedules.compact_map do |entry|
          next unless self.class.due?(self.class.to_schedule(entry), now, unreachable, due_runs(entry.vm_name))
          if entry.destination_ids.empty?
            legacy = config.s3 || next
            {entry, [HostTypes::BackupTarget.legacy(legacy)]}
          else
            next unless entry.destination_ids.all? { |id| available.has_key?(id) }
            {entry, entry.destination_ids.map { |id| available[id] }}
          end
        end
        return 0 if due.empty?
        @running = true
        begin
          slots = Channel(Nil).new(Jobs::Slots.clamp(config.heavy_per_host))
          done = Channel(Nil).new(due.size)
          due.each do |entry, targets|
            slots.send(nil)
            spawn(name: "agent-backup-#{entry.vm_name}") do
              run_one(entry.vm_name, targets, config.age_recipient, now, entry.full_every_days, entry.stream)
            ensure
              slots.receive
              done.send(nil)
            end
          end
          due.size.times { done.receive }
        ensure
          @running = false
        end
        due.size
      end

      private def run_one(vm_name : String, targets : Array(HostTypes::BackupTarget), recipient : String, now : Time, full_every_days : Int32 = 0, stream : Bool = false) : Nil
        prefix = Naming.object_prefix(Destinations.prefix(targets), vm_name, now, next_sequence)
        plan = begin
          Checkpoints.agent_plan(vm_name, full_every_days, now, targets.map(&.id))
        rescue ex
          Log.warn { "couldn't plan a changes-only backup of #{vm_name}, taking a full one instead: #{ex.message}" }
          nil
        end
        request = HostTypes::BackupRequest.new(vm_name, prefix, targets.first.s3, recipient, {"scheduled_by" => "agent"}, plan, stream, targets)
        reporter = @reporters.call("backup", vm_name)
        started_at = now.to_unix
        reporter.started_at = started_at
        ref = reporter.ref
        began = Time.instant
        ended = -> { started_at + (Time.instant - began).total_seconds.to_i64 }
        add_run(vm_name, StoredRun.new(started_at, nil, "running", ref))
        reporter.announce
        reporter.log("can't reach the panel, so the agent is backing up #{vm_name} on its own")
        begin
          result = @runner.call(request, reporter)
          add_run(vm_name, StoredRun.new(started_at, ended.call, "succeeded", ref))
          reporter.finish("succeeded", nil, JSON.parse(result.to_json))
        rescue ex : Jobs::Cancelled
          add_run(vm_name, StoredRun.new(started_at, ended.call, "cancelled", ref))
          reporter.finish("cancelled", "cancelled")
        rescue ex
          message = ex.message || ex.class.name
          Log.warn { "the scheduled backup of #{vm_name} failed: #{message}" }
          add_run(vm_name, StoredRun.new(started_at, ended.call, "failed", ref))
          reporter.finish("failed", message)
        end
      end

      private def due_runs(vm_name : String) : Array(Due::Run)
        load_runs[vm_name]?.try(&.map { |run| Due::Run.new(run.started_at, run.finished_at, run.status) }) || [] of Due::Run
      end

      private def load_runs : Hash(String, Array(StoredRun))
        text = Remote::Agent::State.get(@db, RUNS_KEY)
        text ? Hash(String, Array(StoredRun)).from_json(text) : {} of String => Array(StoredRun)
      rescue JSON::ParseException | JSON::SerializableError
        {} of String => Array(StoredRun)
      end

      private def save_runs(runs : Hash(String, Array(StoredRun))) : Nil
        Remote::Agent::State.set(@db, RUNS_KEY, runs.to_json)
      end

      private def add_run(vm_name : String, run : StoredRun) : Nil
        @runs_lock.synchronize do
          runs = load_runs
          list = (runs[vm_name] ||= [] of StoredRun)
          list.reject! { |existing| existing.started_at == run.started_at }
          list << run
          list.sort_by!(&.started_at)
          list.shift(list.size - KEEP_RUNS) if list.size > KEEP_RUNS
          save_runs(runs)
        end
      end

      private def next_sequence : Int64
        @runs_lock.synchronize do
          value = (Remote::Agent::State.get_int(@db, SEQUENCE_KEY) || 0_i64) + 1
          Remote::Agent::State.set(@db, SEQUENCE_KEY, value.to_s)
          value
        end
      end
    end
  end
end
