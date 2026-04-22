require "./remote"

module Hotdish
  module Remote
    class Liveness
      enum State
        Online
        Offline
        Alerted
      end

      property on_online : Proc(Int64, Nil) = ->(_id : Int64) { }
      property on_offline : Proc(Int64, Nil) = ->(_id : Int64) { }
      property on_alert : Proc(Int64, Nil) = ->(_id : Int64) { }
      property on_resolve : Proc(Int64, Nil) = ->(_id : Int64) { }
      property offline_after : Proc(Int64) = -> { Checkins.dead_after }
      property alert_after : Proc(Int64) = -> { {Checkins.offline_seconds, Checkins.dead_after}.max }

      @seen = {} of Int64 => Int64
      @states = {} of Int64 => State
      @mutex = Mutex.new

      def initialize(@clock : Proc(Int64) = -> { Remote.now })
      end

      def track(host_id : Int64, last_seen : Int64? = nil) : Nil
        @mutex.synchronize do
          @seen[host_id] ||= last_seen || @clock.call
          @states[host_id] ||= State::Online
        end
      end

      def forget(host_id : Int64) : Nil
        @mutex.synchronize do
          @seen.delete(host_id)
          @states.delete(host_id)
        end
      end

      def state(host_id : Int64) : State?
        @mutex.synchronize { @states[host_id]? }
      end

      def seen(host_id : Int64) : Nil
        previous = nil
        @mutex.synchronize do
          previous = @states[host_id]?
          @seen[host_id] = @clock.call
          @states[host_id] = State::Online
        end
        case previous
        when nil
          on_online.call(host_id)
        when State::Offline
          on_online.call(host_id)
        when State::Alerted
          on_online.call(host_id)
          on_resolve.call(host_id)
        end
      end

      def tick : Nil
        now = @clock.call
        offline = offline_after.call
        alert = {alert_after.call, offline}.max
        transitions = [] of {Int64, Symbol}
        @mutex.synchronize do
          @seen.each do |host_id, last|
            age = now - last
            current = @states[host_id]
            if age >= offline && current.online?
              @states[host_id] = State::Offline
              transitions << {host_id, :offline}
              current = State::Offline
            end
            if age >= alert && current.offline?
              @states[host_id] = State::Alerted
              transitions << {host_id, :alert}
            end
          end
        end
        transitions.each do |(host_id, kind)|
          kind == :offline ? on_offline.call(host_id) : on_alert.call(host_id)
        end
      end

      def last_seen(host_id : Int64) : Int64?
        @mutex.synchronize { @seen[host_id]? }
      end
    end
  end
end
