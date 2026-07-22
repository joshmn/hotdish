require "./jobs/runner"
require "./audit"
require "./hosts"
require "./host_hardening/choices"
require "./host_hardening/policy"
require "./host_hardening/checklist"

module Hotdish
  module HostHardening
    Log = ::Log.for("hardening")

    class_property settle : Time::Span = 20.seconds
    class_property confirm_window : Time::Span = 100.seconds
    class_property retry_every : Time::Span = 5.seconds
    class_property connect_delay : Time::Span = 15.seconds

    NOTHING_TO_CONFIRM = "nothing to confirm"

    @@installing = Set(String).new
    @@mutex = Mutex.new

    def self.harden(host_id : Int64, name : String, actor : Audit::Actor) : Int64
      Audit.record("host.harden", actor, target: "host:#{name}")
      Jobs.enqueue("host.harden", host_id: host_id, actor: actor, subject: Jobs::Subject.host(host_id, name)) do |reporter|
        run_harden(host_id, name, reporter)
      end
    end

    def self.undo(host_id : Int64, name : String, actor : Audit::Actor) : Int64
      Audit.record("host.unharden", actor, target: "host:#{name}")
      Hotdish.db.writer.exec("UPDATE hosts SET unhardened_at = unixepoch(), harden_error = NULL, hardened_choices = NULL WHERE id = ?", host_id)
      Jobs.enqueue("host.unharden", host_id: host_id, actor: actor, subject: Jobs::Subject.host(host_id, name)) do |reporter|
        reporter.phase("undoing the hardening on #{name}")
        live(host_id, name).harden("undo").each_line { |line| reporter.log(line) }
        refresh_quietly(host_id)
      end
    end

    def self.run_harden(host_id : Int64, name : String, reporter : Jobs::Reporter) : Nil
      reporter.phase("checking #{name}")
      choices = Policy.effective(host_id)
      checks = refresh(host_id, live(host_id, name))
      raise Host::Error.new(outdated_message(name)) unless Checklist.current?(checks)
      unless choices.factory? || choices_supported?(host_id)
        raise Host::Error.new(Choices.update_message(name))
      end
      reporter.phase("hardening #{name}")
      reporter.log("applying your choices: #{choices.summary}")
      output = live(host_id, name).harden_apply(choices)
      output.each_line { |line| reporter.log(line) }
      confirm(host_id, name, reporter) unless output.includes?(NOTHING_TO_CONFIRM)
      Hotdish.db.writer.exec("UPDATE hosts SET hardened_at = unixepoch(), harden_error = NULL, hardened_choices = ? WHERE id = ?", choices.to_json, host_id)
      refresh_quietly(host_id)
    rescue error
      Hotdish.db.writer.exec("UPDATE hosts SET harden_error = ? WHERE id = ?", (error.message || error.class.name)[0, 1000], host_id)
      refresh_quietly(host_id)
      raise error
    end

    def self.confirm(host_id : Int64, name : String, reporter : Jobs::Reporter) : Nil
      reporter.phase("checking that #{name} is still reachable")
      reporter.log("waiting #{settle.total_seconds.to_i} seconds for the connection to settle")
      sleep settle
      deadline = Time.instant + confirm_window
      last_error = "no answer"
      loop do
        reporter.check_cancelled!
        begin
          live(host_id, name).harden("confirm").each_line { |line| reporter.log(line) }
          return
        rescue error : Host::Error
          last_error = error.message || last_error
        end
        break if Time.instant > deadline
        sleep retry_every
      end
      raise Host::Error.new("couldn't reach #{name} to confirm the hardening (#{last_error}), so the host rolls it back by itself within a couple of minutes")
    end

    def self.outdated_message(name : String) : String
      "update #{name} first, its agent is older than the panel and can't run the new hardening. Use Upgrade agent on the Hosts page, then try again"
    end

    def self.refresh(host_id : Int64, live : Host) : Array(HostTypes::HardeningCheck)
      checks = live.hardening(Policy.effective(host_id))
      store(host_id, checks, live.hardening_choices?)
      checks
    end

    def self.refresh_quietly(host_id : Int64) : Nil
      live = Hosts.get?(host_id) || return
      refresh(host_id, live)
    rescue error
      Log.debug { "couldn't refresh the hardening checks for host #{host_id}: #{error.message}" }
    end

    def self.store(host_id : Int64, checks : Array(HostTypes::HardeningCheck), choices_ok : Bool = false) : Nil
      Hotdish.db.writer.exec("UPDATE hosts SET hardening_checks = ?, hardening_checked_at = unixepoch(), hardening_choices_ok = ? WHERE id = ?", checks.to_json, choices_ok ? 1 : 0, host_id)
      tailscale = Checklist.tailscale?(checks)
      Hotdish.db.writer.exec("UPDATE hosts SET tailscale = ? WHERE id = ?", tailscale ? 1 : 0, host_id) unless tailscale.nil?
    end

    def self.cached(host_id : Int64) : Array(HostTypes::HardeningCheck)?
      Checklist.parse(Hotdish.db.reader.query_one?("SELECT hardening_checks FROM hosts WHERE id = ?", host_id, as: String?))
    end

    def self.last_error(host_id : Int64) : String?
      Hotdish.db.reader.query_one?("SELECT harden_error FROM hosts WHERE id = ?", host_id, as: String?)
    end

    def self.choices_supported?(host_id : Int64) : Bool
      row = Hotdish.db.reader.query_one?("SELECT kind, hardening_choices_ok FROM hosts WHERE id = ?", host_id, as: {String, Int64})
      return false unless row
      row[0] == "local" || row[1] == 1
    end

    def self.hardened?(host_id : Int64) : Bool
      row = Hotdish.db.reader.query_one?("SELECT hardened_at, unhardened_at FROM hosts WHERE id = ?", host_id, as: {Int64?, Int64?})
      return false unless row
      hardened, unhardened = row
      !hardened.nil? && (unhardened.nil? || hardened >= unhardened)
    end

    def self.applied_choices(host_id : Int64) : Choices?
      raw = Hotdish.db.reader.query_one?("SELECT hardened_choices FROM hosts WHERE id = ?", host_id, as: String?)
      raw.try { |json| Choices.from_json(json) }
    rescue JSON::ParseException | JSON::SerializableError
      nil
    end

    def self.choices_changed?(host_id : Int64) : Bool
      return false unless hardened?(host_id)
      applied = applied_choices(host_id) || Choices.new
      !applied.same_as?(Policy.effective(host_id))
    end

    def self.save_choices(host_id : Int64, name : String, overrides : Hash(String, String), actor : Audit::Actor) : Int64?
      before = Policy.effective(host_id)
      Policy.save_overrides(host_id, overrides)
      after = Policy.effective(host_id)
      Audit.record("host.hardening_choices", actor, target: "host:#{name}", details: overrides)
      return nil if before.same_as?(after) && !choices_changed?(host_id)
      return nil unless hardened?(host_id) && Hosts.get?(host_id) && running_job(host_id).nil?
      Audit.record("host.harden", actor, target: "host:#{name}", details: {"reason" => "choices changed"})
      Jobs.enqueue("host.harden", host_id: host_id, actor: actor, subject: Jobs::Subject.host(host_id, name)) do |reporter|
        reporter.log("your hardening choices for #{name} changed, so the panel is applying them now. if it can't reach #{name} afterwards, the host rolls the change back by itself")
        run_harden(host_id, name, reporter)
      end
    end

    def self.running_job(host_id : Int64) : Int64?
      Hotdish.db.reader.query_one?("SELECT id FROM jobs WHERE host_id = ? AND kind IN ('host.harden', 'host.unharden') AND status IN ('queued', 'running') ORDER BY id DESC LIMIT 1", host_id, as: Int64)
    end

    def self.start_installing(name : String) : Nil
      @@mutex.synchronize { @@installing << name }
    end

    def self.done_installing(name : String) : Nil
      @@mutex.synchronize { @@installing.delete(name) }
    end

    def self.installing?(name : String) : Bool
      @@mutex.synchronize { @@installing.includes?(name) }
    end

    def self.claim_automatic(host_id : Int64) : Bool
      Hotdish.db.writer.exec("UPDATE hosts SET auto_hardened_at = unixepoch() WHERE id = ? AND auto_hardened_at IS NULL", host_id).rows_affected == 1
    end

    def self.on_connect(host_id : Int64) : Nil
      spawn(name: "hardening-connect-#{host_id}") do
        sleep connect_delay
        automatic(host_id)
      rescue error
        Log.warn(exception: error) { "the automatic hardening check for host #{host_id} didn't run" }
      end
    end

    def self.automatic(host_id : Int64) : Int64?
      row = Hotdish.db.reader.query_one?(<<-SQL, host_id, as: {String, String, Int64?, Int64?, Int64?})
        SELECT name, kind, hardened_at, unhardened_at, auto_hardened_at FROM hosts WHERE id = ?
        SQL
      return nil unless row
      name, kind, hardened, unhardened, automatic = row
      live = Hosts.get?(host_id) || return nil
      checks = begin
        refresh(host_id, live)
      rescue error
        Log.info { "couldn't read the hardening checks on #{name}: #{error.message}" }
        return nil
      end
      return nil unless Policy.auto?
      return nil unless kind == "remote" && hardened.nil? && unhardened.nil? && automatic.nil?
      return nil if installing?(name) || undone_before?(name) || running_job(host_id)
      return nil unless Checklist.current?(checks)
      choices = Policy.effective(host_id)
      return skipped_for_choices(host_id, name) unless choices.factory? || choices_supported?(host_id)
      return nil unless claim_automatic(host_id)
      return nil if Checklist.build(checks, choices).fixes.empty?
      Audit.record("host.harden", Audit::Actor.system, target: "host:#{name}", details: {"automatic" => "true"})
      Jobs.enqueue("host.harden", host_id: host_id, actor: Audit::Actor.system, subject: Jobs::Subject.host(host_id, name)) do |reporter|
        reporter.log("#{name} hasn't been hardened yet, so the panel is hardening it now, once. it won't do this again on its own, and you can undo it from the Security section on #{name}'s Maintenance tab")
        run_harden(host_id, name, reporter)
      end
    end

    def self.skipped_for_choices(host_id : Int64, name : String) : Int64?
      version = Hotdish.db.reader.query_one?("SELECT agent_version FROM hosts WHERE id = ?", host_id, as: String?) || "unknown"
      params = {"skipped_for" => version}
      Log.info { "not hardening #{name} automatically, its agent (#{version}) can't use your hardening choices" }
      seen = Hotdish.db.reader.query_one("SELECT COUNT(*) FROM jobs WHERE host_id = ? AND kind = 'host.harden' AND params = ?", host_id, params.to_json, as: Int64)
      return nil if seen > 0
      Jobs.enqueue("host.harden", host_id: host_id, actor: Audit::Actor.system, params: params, subject: Jobs::Subject.host(host_id, name)) do |reporter|
        reporter.log("#{name} hasn't been hardened yet, but its agent (#{version}) is older than the panel and only knows the standard hardening, and your hardening choices aren't the standard ones")
        reporter.log("so the panel left #{name} alone. upgrade the agent from the Agent section on #{name}'s Maintenance tab, and the panel hardens it with your choices once it reconnects")
        raise Host::Error.new(Choices.update_message(name))
      end
    end

    def self.undone_before?(name : String) : Bool
      Hotdish.db.reader.query_one("SELECT COUNT(*) FROM audit_log WHERE action = 'host.unharden' AND target = ?", "host:#{name}", as: Int64) > 0
    end

    private def self.live(host_id : Int64, name : String) : Host
      Hosts.get?(host_id) || raise Host::AgentUnavailable.new("#{name} isn't connected")
    end
  end
end
