require "../audit"
require "../runtime"
require "./vm"
require "./pending"
require "./service/config"

module Hotdish
  module VMs
    module Restarts
      Log = ::Log.for("vms.restarts")

      ACTOR       = Audit::Actor.new("schedule")
      MAX_AHEAD   = 90.days
      SWEEP_EVERY = 5.minutes

      record Scheduled, vm_id : Int64, run_at : Int64, actor : String, created_at : Int64, last_error : String? do
        include JSON::Serializable
      end

      @@swept_at = 0_i64

      def self.start : Nil
        Runtime.every(1.minute, "vm-restarts") { tick(Time.utc) }
      end

      def self.find?(vm_id : Int64) : Scheduled?
        Hotdish.db.reader.query_one?("SELECT vm_id, run_at, actor, created_at, last_error FROM vm_restarts WHERE vm_id = ?", vm_id, as: {Int64, Int64, String, Int64, String?}).try do |row|
          Scheduled.new(*row)
        end
      end

      def self.all : Array(Scheduled)
        Hotdish.db.reader.query_all("SELECT vm_id, run_at, actor, created_at, last_error FROM vm_restarts ORDER BY run_at", as: {Int64, Int64, String, Int64, String?}).map do |row|
          Scheduled.new(*row)
        end
      end

      def self.schedule(vm : VM, at : Time, actor : Audit::Actor, now : Time = Time.utc) : Scheduled
        details = {"at" => at.to_utc.to_rfc3339}
        Service.guarded(vm, actor, "vm.restart_scheduled", details) do |current|
          raise ValidationError.new("pick a time in the future") if at <= now
          raise ValidationError.new("pick a time within the next #{MAX_AHEAD.days} days") if at > now + MAX_AHEAD
          store(current.id, at, actor, now)
        end
      end

      def self.store(vm_id : Int64, at : Time, actor : Audit::Actor, now : Time = Time.utc) : Scheduled
        Hotdish.db.writer.exec(
          "INSERT INTO vm_restarts (vm_id, run_at, actor, created_at) VALUES (?, ?, ?, ?) ON CONFLICT (vm_id) DO UPDATE SET run_at = excluded.run_at, actor = excluded.actor, created_at = excluded.created_at, last_error = NULL",
          vm_id, at.to_unix, actor.name, now.to_unix
        )
        Repo.publish_state(vm_id)
        find?(vm_id).not_nil!
      end

      def self.cancel(vm : VM, actor : Audit::Actor) : Nil
        found = find?(vm.id) || raise NotFoundError.new("#{vm.name} has no restart scheduled")
        Hotdish.db.writer.exec("DELETE FROM vm_restarts WHERE vm_id = ?", vm.id)
        Audit.record("vm.restart_cancelled", actor, vm.name, {"at" => Time.unix(found.run_at).to_rfc3339})
        Repo.publish_state(vm.id)
      end

      def self.tick(now : Time = Time.utc) : Nil
        due(now).each do |scheduled|
          break if Runtime.stopping?
          run(scheduled, now)
        end
        sweep(now)
      end

      def self.due(now : Time) : Array(Scheduled)
        Hotdish.db.reader.query_all("SELECT vm_id, run_at, actor, created_at, last_error FROM vm_restarts WHERE run_at <= ? ORDER BY run_at", now.to_unix, as: {Int64, Int64, String, Int64, String?}).map do |row|
          Scheduled.new(*row)
        end
      end

      def self.run(scheduled : Scheduled, now : Time) : Nil
        vm = Repo.find?(scheduled.vm_id)
        unless vm
          drop(scheduled.vm_id)
          return
        end
        details = {"scheduled_by" => scheduled.actor, "scheduled_for" => Time.unix(scheduled.run_at).to_rfc3339}
        unless vm.ready?
          drop(vm.id)
          Audit.record("vm.restart", ACTOR, vm.name, details.merge({"error" => "skipped because #{vm.name} was #{vm.status}"}), Audit::Result::Failed)
          Log.warn { "skipped the scheduled restart of #{vm.name} because it was #{vm.status}" }
          return
        end
        state = Pending.refresh(vm)
        unless state
          retry_later(vm, "#{vm.name}'s host didn't answer, trying again in a minute")
          return
        end
        unless state.waiting?
          drop(vm.id)
          Audit.record("vm.restart", ACTOR, vm.name, details.merge({"skipped" => "nothing was waiting for a restart"}))
          Log.info { "skipped the scheduled restart of #{vm.name}, nothing was waiting on a restart" }
          return
        end
        Service.restart(vm, ACTOR, "scheduled", details)
        drop(vm.id)
        Log.info { "started the scheduled restart of #{vm.name}" }
      rescue error : BusyError
        vm.try { |found| retry_later(found, error.message.to_s) }
      rescue error : Error
        drop(scheduled.vm_id)
        Log.warn { "the scheduled restart of vm #{scheduled.vm_id} didn't start: #{error.message}" }
      end

      def self.sweep(now : Time) : Nil
        return if now.to_unix - @@swept_at < SWEEP_EVERY.total_seconds.to_i64
        @@swept_at = now.to_unix
        Pending.waiting_ids.each do |id|
          break if Runtime.stopping?
          Repo.find?(id).try { |vm| Pending.refresh(vm) }
        end
      end

      def self.reset! : Nil
        @@swept_at = 0_i64
      end

      private def self.retry_later(vm : VM, message : String) : Nil
        Hotdish.db.writer.exec("UPDATE vm_restarts SET last_error = ? WHERE vm_id = ?", message, vm.id)
      end

      private def self.drop(vm_id : Int64) : Nil
        Hotdish.db.writer.exec("DELETE FROM vm_restarts WHERE vm_id = ?", vm_id)
        Repo.publish_state(vm_id)
      end
    end
  end
end
