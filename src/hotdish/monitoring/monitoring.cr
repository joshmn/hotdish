require "../byte_size"
require "../duration_text"
require "log"
require "./ring_buffer"
require "./store"
require "./period"

module Hotdish
  module Monitoring
    Log = ::Log.for("monitoring")

    class Error < Exception
    end

    class ValidationError < Error
    end

    def self.services : Services
      Hotdish.application.monitoring
    end

    def self.clock : Proc(Time)
      services.clock
    end

    def self.clock=(clock : Proc(Time)) : Proc(Time)
      services.clock = clock
    end

    def self.store : Store
      services.store
    end

    def self.now : Time
      clock.call
    end

    def self.now_unix : Int64
      now.to_unix
    end

    def self.reset! : Nil
      store.clear
      services.timed_calls.clear
      services.clock = -> { Time.utc }
    end

    def self.latest_host(host_id : Int64) : HostTypes::HostStats?
      store.latest_host(host_id).try(&.stats)
    end

    def self.latest_vm(name : String) : HostTypes::DomainStats?
      store.latest_vm(name).try(&.stats)
    end

    def self.in_flight?(key : String) : Bool
      services.timed_calls.in_flight?(key)
    end

    def self.with_timeout(span : Time::Span, key : String? = nil, &block : -> T) : T? forall T
      services.timed_calls.call(span, key, &block)
    end

    def self.bytes_text(value : Int64) : String
      ByteSize.new(value).compact
    end

    def self.finite?(*values : Float64) : Bool
      values.all?(&.finite?)
    end

    def self.span_text(seconds : Int | Float) : String
      DurationText.new(seconds).short
    end

    def self.number_text(value : Float64) : String
      value == value.to_i64 ? value.to_i64.to_s : value.round(1).to_s
    end

    def self.start : Nil
      return if services.started.swap(true)
      Sampler.run_loops
      Rollup.run_loops
      Engine.run_loops
      HostHealth.start
      Checks.run_loops
      DeadMan.start
    end
  end
end

require "./history"
require "./custom"
require "./custom/configuration"
require "./custom/history"
require "./rollup"
require "./bandwidth"
require "./sampler"
require "./rules"
require "./notification"
require "./webhook"
require "./alert_channels"
require "./notifier"
require "./alerts"
require "./engine"
require "./host_health"
require "./crashes"
require "./checks"
require "./dead_man"
require "../mailer"
