require "./monitoring"
require "./findings"
require "./conditions"
require "./alert_reconciler"
require "./smart_refresh"

module Hotdish
  module Monitoring
    module Engine
      DEFAULT_VM_DISK = Conditions::VmDisk::DEFAULT_VM_DISK

      def self.clear_after : Int32
        Monitoring.services.reconciler.clear_after
      end

      def self.clear_after=(count : Int32) : Int32
        Monitoring.services.reconciler.clear_after = count
      end

      def self.reset! : Nil
        Monitoring.services.reconciler = AlertReconciler.new
      end

      def self.run_loops : Nil
        Runtime.every(30.seconds, "monitoring-alerts") { tick }
        Runtime.every(60.seconds, "monitoring-smart") { SmartRefresh.everywhere }
      end

      def self.tick : Nil
        run
        Custom.evaluate
        Alerts.renotify
      end

      def self.run : Nil
        now = Monitoring.now_unix
        Rules.all.each do |rule|
          if !rule.enabled
            Monitoring.services.reconciler.disable(rule.key)
          elsif findings = evaluate?(rule, now)
            Monitoring.services.reconciler.reconcile(rule.key, findings)
          end
        rescue error
          Log.warn(exception: error) { "couldn't evaluate rule #{rule.key}" }
        end
      end

      def self.evaluate(rule : Rule, now : Int64) : Findings
        evaluate?(rule, now) || Findings.new(Set(Int64).new)
      end

      private def self.evaluate?(rule : Rule, now : Int64) : Findings?
        Conditions.find?(rule.key).try(&.call(rule, now))
      end

      def self.fresh_seconds : Int64
        ObservedHosts.fresh_seconds
      end

      def self.sample_slop : Int64
        ObservedHosts.sample_slop
      end

      def self.refresh_smart(host : Host, now : Int64 = Monitoring.now_unix) : Nil
        SmartRefresh.new(host, now).call
      end

      def self.quiet_hosts(now : Int64, limit : Int64 = QuietHosts.offline_limit) : Array({Int64, String, Int64})
        QuietHosts.new(now, limit).call
      end
    end
  end
end
