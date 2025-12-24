require "./jobs/runner"
require "./audit"
require "./hosts"

module Hotdish
  module HostHardening
    class_property settle : Time::Span = 20.seconds
    class_property confirm_window : Time::Span = 100.seconds
    class_property retry_every : Time::Span = 5.seconds

    def self.harden(host_id : Int64, name : String, actor : Audit::Actor) : Int64
      Audit.record("host.harden", actor, target: "host:#{name}")
      Jobs.enqueue("host.harden", host_id: host_id, actor: actor.name) do |reporter|
        run_harden(host_id, name, reporter)
      end
    end

    def self.undo(host_id : Int64, name : String, actor : Audit::Actor) : Int64
      Audit.record("host.unharden", actor, target: "host:#{name}")
      Jobs.enqueue("host.unharden", host_id: host_id, actor: actor.name) do |reporter|
        reporter.phase("undoing the hardening on #{name}")
        live(host_id, name).harden("undo").each_line { |line| reporter.log(line) }
      end
    end

    def self.run_harden(host_id : Int64, name : String, reporter : Jobs::Reporter) : Nil
      reporter.phase("hardening #{name}")
      live(host_id, name).harden("apply").each_line { |line| reporter.log(line) }
      reporter.phase("checking that #{name} is still reachable")
      reporter.log("waiting #{settle.total_seconds.to_i} seconds for the connection to settle")
      sleep settle
      deadline = Time.monotonic + confirm_window
      last_error = "no answer"
      loop do
        reporter.check_cancelled!
        begin
          live(host_id, name).harden("confirm").each_line { |line| reporter.log(line) }
          return
        rescue error : Host::Error
          last_error = error.message || last_error
        end
        break if Time.monotonic > deadline
        sleep retry_every
      end
      raise Host::Error.new("couldn't reach #{name} to keep the hardening (#{last_error}). it undoes itself within a couple of minutes")
    end

    private def self.live(host_id : Int64, name : String) : Host
      Hosts.get?(host_id) || raise Host::AgentUnavailable.new("#{name} isn't connected")
    end
  end
end
