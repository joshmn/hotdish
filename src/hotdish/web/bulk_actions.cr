require "json"
require "../audit"
require "../keys"
require "../vms/service"
require "../backups/service"
require "../snapshots/service"
require "./presenters/backups_presenter"

module Hotdish
  module Web
    module BulkActions
      Log = ::Log.for("web.bulk")

      MAX         = 50
      ACTIONS     = ["snapshot", "backup", "reboot"]
      LISTED      = 3
      STILL_GOING = "didn't finish rebooting in time, it may still be going"

      class_property reboot_timeout : Time::Span = 30.seconds

      record Result, name : String, ok : Bool, message : String do
        include JSON::Serializable

        def failure_text : String
          text = message.starts_with?(name) ? message : "#{name}: #{message}"
          text.ends_with?('.') ? text : "#{text}."
        end
      end

      record Outcome, action : String, results : Array(Result) do
        def ok_count : Int32
          results.count(&.ok)
        end

        def failed_count : Int32
          results.size - ok_count
        end

        def to_json(json : JSON::Builder) : Nil
          json.object do
            json.field "action", action
            json.field "ok", ok_count
            json.field "failed", failed_count
            json.field "results", results
          end
        end

        def flash_kind : String
          return "success" if failed_count == 0
          ok_count == 0 ? "danger" : "warning"
        end

        def flash_text : String
          parts = [headline]
          failures = results.reject(&.ok)
          failures.first(LISTED).each { |result| parts << result.failure_text }
          parts << "#{failures.size - LISTED} more failed." if failures.size > LISTED
          parts.join(" ")
        end

        private def headline : String
          one = results.find(&.ok).try(&.name)
          single = ok_count == 1 ? one : "#{ok_count} VMs"
          case action
          when "snapshot" then ok_count == 0 ? "No snapshots were queued." : "#{ok_count == 1 ? "Snapshot" : "Snapshots"} queued for #{single}."
          when "backup"   then ok_count == 0 ? "No backups were queued." : "#{ok_count == 1 ? "Backup" : "Backups"} queued for #{single}."
          else                 ok_count == 0 ? "Nothing was rebooted." : "Rebooted #{single}."
          end
        end
      end

      def self.run(action : String, names : Array(String), actor : Audit::Actor) : Outcome
        raise Hotdish::VMs::ValidationError.new("the action has to be snapshot, backup or reboot") unless ACTIONS.includes?(action)
        names = names.map(&.strip).reject(&.empty?).uniq!
        raise Hotdish::VMs::ValidationError.new("pick at least one VM") if names.empty?
        raise Hotdish::VMs::ValidationError.new("bulk actions take #{MAX} VMs at most, you picked #{names.size}") if names.size > MAX
        found = names.map { |name| {name, Hotdish::VMs::Repo.find_by_name?(name)} }
        results = action == "reboot" ? reboot_all(found, actor) : found.map { |(name, vm)| vm ? attempt(action, vm, actor) : missing(name) }
        outcome = Outcome.new(action, results)
        Audit.record("vm.bulk", actor, details: {"action" => action, "count" => names.size.to_s, "ok" => outcome.ok_count.to_s, "failed" => outcome.failed_count.to_s})
        outcome
      end

      def self.missing(name : String) : Result
        Result.new(name, false, "there's no VM with that name")
      end

      def self.reboot_all(found : Array({String, Hotdish::VMs::VM?}), actor : Audit::Actor) : Array(Result)
        pending = found.map do |(_, vm)|
          next nil unless vm
          channel = Channel(Result).new(1)
          spawn { channel.send(attempt("reboot", vm, actor)) }
          channel
        end
        deadline = Time.instant + reboot_timeout
        found.map_with_index do |(name, vm), index|
          channel = pending[index]
          next missing(name) unless vm && channel
          left = {deadline - Time.instant, Time::Span.zero}.max
          select
          when result = channel.receive
            result
          when timeout(left)
            Result.new(vm.name, false, STILL_GOING)
          end
        end
      end

      def self.attempt(action : String, vm : Hotdish::VMs::VM, actor : Audit::Actor) : Result
        Result.new(vm.name, true, perform(action, vm, actor))
      rescue error : Hotdish::VMs::Error | Hotdish::Host::Error | Hotdish::Backups::Error | Hotdish::Keys::Error
        Log.info { "bulk #{action} on #{vm.name} refused: #{error.message}" }
        Result.new(vm.name, false, error.message || "it didn't work")
      rescue error
        Log.error(exception: error) { "bulk #{action} on #{vm.name} failed" }
        Result.new(vm.name, false, "the panel hit an error, check the logs")
      end

      def self.perform(action : String, vm : Hotdish::VMs::VM, actor : Audit::Actor) : String
        case action
        when "snapshot"
          Hotdish::Snapshots::Service.create_without_waiting(vm, nil, actor)
          "snapshot queued"
        when "backup"
          Hotdish::VMs::Service.ensure_ready!(vm)
          readiness = Presenters::BackupsPresenter.readiness(vm.host_id)
          raise Hotdish::Backups::Error.new(not_ready(readiness)) unless readiness.ready?
          Hotdish::Backups::Service.backup_now(vm, actor)
          "backup queued"
        else
          Hotdish::VMs::Service.reboot(vm, actor)
          "rebooted"
        end
      end

      def self.not_ready(readiness : Presenters::BackupsPresenter::Readiness) : String
        missing = [] of String
        missing << "no backup destination is set up" unless readiness.s3
        missing << "the backup key is missing" unless readiness.key
        "backups can't run: #{missing.join(" and ")}"
      end
    end
  end
end
