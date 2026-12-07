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

    class_property clock : Proc(Time) = -> { Time.utc }
    class_getter store : Store = Store.new

    def self.now : Time
      clock.call
    end

    def self.now_unix : Int64
      now.to_unix
    end

    def self.reset! : Nil
      store.clear
      @@in_flight.clear
      @@clock = -> { Time.utc }
    end

    def self.latest_host(host_id : Int64) : HostTypes::HostStats?
      store.latest_host(host_id).try(&.stats)
    end

    def self.latest_vm(name : String) : HostTypes::DomainStats?
      store.latest_vm(name).try(&.stats)
    end

    @@in_flight = Set(String).new

    def self.in_flight?(key : String) : Bool
      @@in_flight.includes?(key)
    end

    def self.with_timeout(span : Time::Span, key : String? = nil, &block : -> T) : T? forall T
      if key
        return nil if @@in_flight.includes?(key)
        @@in_flight << key
      end
      channel = Channel(T?).new(1)
      spawn(name: "monitoring-timeout") do
        begin
          channel.send(block.call)
        rescue error
          Log.warn(exception: error) { "a background call failed" }
          channel.send(nil)
        ensure
          @@in_flight.delete(key) if key
        end
      end
      select
      when result = channel.receive
        result
      when timeout(span)
        Log.warn { "a background call gave up after #{span.total_seconds.to_i}s" }
        nil
      end
    end

    def self.bytes_text(value : Int64) : String
      units = ["B", "KB", "MB", "GB", "TB", "PB"]
      size = value.to_f
      unit = 0
      while size >= 1024 && unit < units.size - 1
        size /= 1024
        unit += 1
      end
      unit == 0 ? "#{value} B" : "#{size.round(size < 10 ? 1 : 0).to_s.chomp(".0")} #{units[unit]}"
    end

    def self.finite?(*values : Float64) : Bool
      values.all?(&.finite?)
    end

    def self.span_text(seconds : Int | Float) : String
      total = seconds.to_i64
      return "#{total}s" if total < 60
      return "#{total // 60}m" if total < 3600
      hours = total // 3600
      minutes = (total % 3600) // 60
      minutes == 0 ? "#{hours}h" : "#{hours}h #{minutes}m"
    end

    def self.number_text(value : Float64) : String
      value == value.to_i64 ? value.to_i64.to_s : value.round(1).to_s
    end

    @@started = false

    def self.start : Nil
      return if @@started
      @@started = true
      Sampler.run_loops
      Rollup.run_loops
      Engine.run_loops
      Checks.run_loops
      DeadMan.start
    end
  end
end

require "./history"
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
require "./crashes"
require "./checks"
require "./dead_man"
require "../mailer"
