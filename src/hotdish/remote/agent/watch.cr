require "../remote"
require "../protocol"
require "./event_store"
require "./notifier"

module Hotdish
  module Remote
    module Agent
      class Watch
        UNREACHABLE_AFTER = 24 * 3600
        REPEAT_EVERY      = 24 * 3600
        DIRECT_AFTER      = 300
        PERSIST_EVERY     = 300

        getter? connected : Bool = false
        property emit_alert : Proc(Protocol::AlertEvent, Nil) = ->(_event : Protocol::AlertEvent) { }

        @last_connected : Int64
        @persisted_at : Int64 = 0_i64
        @deadman_at : Int64 = 0_i64
        @firing : Set(String)
        @since = {} of String => Int64

        def initialize(@db : Database, @configs : ConfigStore, @link : Link, @notifier : Notifier, @pinger : Pinger, now : Int64 = Remote.now)
          @last_connected = State.get_int(@db, "last_connected") || now
          @firing = (State.get(@db, "firing") || "").split(',').reject(&.empty?).to_set
        end

        def last_connected : Int64
          @last_connected
        end

        def connected!(now : Int64 = Remote.now) : Nil
          @connected = true
          @last_connected = now
          if now - @persisted_at >= PERSIST_EVERY
            @persisted_at = now
            State.set(@db, "last_connected", now.to_s)
          end
          resolve_unreachable
        end

        def disconnected!(now : Int64 = Remote.now) : Nil
          @connected = false
          @last_connected = now
          @persisted_at = now
          State.set(@db, "last_connected", now.to_s)
        end

        def responsible?(config : AgentConfig) : Bool
          config.lowest_host_id == @link.host_id
        end

        def tick(now : Int64 = Remote.now) : Nil
          config = @configs.load
          return unless config
          unreachable(config, now)
          dead_man(config, now)
        end

        def unreachable(config : AgentConfig, now : Int64) : Nil
          return if @connected
          return unless now - @last_connected >= UNREACHABLE_AFTER
          return unless responsible?(config)
          return unless config.rule("panel_unreachable") || config.rules.none? { |rule| rule.key == "panel_unreachable" }
          last = State.get_int(@db, "unreachable_notified_at")
          return if last && now - last < REPEAT_EVERY
          hours = (now - @last_connected) // 3600
          body = "#{@link.host_name} hasn't been able to reach the Hotdish panel for #{hours} hours. VMs, backups and local alerts keep running."
          @notifier.deliver(config, "[firing] Panel unreachable", body, "firing", "panel_unreachable")
          State.set(@db, "unreachable_notified_at", now.to_s)
        end

        def resolve_unreachable : Nil
          return unless State.get(@db, "unreachable_notified_at")
          State.delete(@db, "unreachable_notified_at")
          config = @configs.load || return
          @notifier.deliver(config, "[resolved] Panel unreachable", "#{@link.host_name} can reach the Hotdish panel again.", "resolved", "panel_unreachable")
        end

        def dead_man(config : AgentConfig, now : Int64) : Nil
          target = config.deadman || return
          interval = {target.interval_seconds, 10}.max
          return if now - @deadman_at < interval
          @deadman_at = now
          @pinger.ping(target.url)
        end

        def evaluate(stats : HostTypes::HostStats, now : Int64 = Remote.now) : Nil
          config = @configs.load || return
          subject = "host:#{@link.host_name}"
          check(config, "host_disk", subject, now, 0, worst_disk(stats) >= (config.rule("host_disk").try(&.threshold) || 85.0), "A disk on #{@link.host_name} is #{worst_disk(stats).round(1)}% full.")
          ram_for = config.rule("host_ram").try(&.duration_seconds) || 300
          check(config, "host_ram", subject, now, ram_for, stats.memory_percent >= (config.rule("host_ram").try(&.threshold) || 90.0), "Memory on #{@link.host_name} is #{stats.memory_percent}% used.")
          check(config, "libvirtd_down", subject, now, 0, !stats.libvirtd_up, "libvirtd is not running on #{@link.host_name}.")
          check(config, "mdraid_degraded", subject, now, 0, stats.raid.any?(&.degraded), "An mdraid array on #{@link.host_name} is degraded.")
        end

        private def worst_disk(stats : HostTypes::HostStats) : Float64
          stats.disks.max_of?(&.percent) || 0.0
        end

        private def check(config : AgentConfig, key : String, subject : String, now : Int64, hold : Int32, breached : Bool, message : String) : Nil
          unless config.rule(key)
            transition(key, subject, false, message, now)
            return
          end
          if breached
            since = (@since[key] ||= now)
            transition(key, subject, true, message, now) if now - since >= hold
          else
            @since.delete(key)
            transition(key, subject, false, message, now)
          end
        end

        private def transition(key : String, subject : String, firing : Bool, message : String, now : Int64) : Nil
          was = @firing.includes?(key)
          return if was == firing
          if firing
            @firing << key
            save_firing
            emit_alert.call(Protocol::AlertEvent.new("fire", key, subject, message))
            direct("[firing] #{key}", message, "firing", now, key)
          else
            @firing.delete(key)
            save_firing
            emit_alert.call(Protocol::AlertEvent.new("resolve", key, subject))
          end
        end

        private def save_firing : Nil
          State.set(@db, "firing", @firing.to_a.sort.join(','))
        end

        private def direct(title : String, message : String, status : String, now : Int64, rule : String) : Nil
          return if @connected || now - @last_connected < DIRECT_AFTER
          config = @configs.load || return
          @notifier.deliver(config, title, message, status, rule)
        end
      end
    end
  end
end
