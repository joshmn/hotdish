module Hotdish
  module Monitoring
    class AlertReconciler
      property clear_after : Int32 = 3

      @streaks = Hash({String, String}, Int32).new

      def disable(rule_key : String) : Nil
        Alerts.firing_for(rule_key).each do |alert|
          @streaks.delete({rule_key, alert.subject})
          Alerts.resolve(rule_key, alert.subject)
        end
      end

      def reconcile(rule_key : String, findings : Findings) : Nil
        findings.bad.each do |subject, (message, host_id)|
          @streaks.delete({rule_key, subject})
          Alerts.fire(rule_key, subject, message, host_id)
        end
        scope = findings.scope
        Alerts.firing_for(rule_key).each do |alert|
          streak_key = {rule_key, alert.subject}
          next if findings.bad.has_key?(alert.subject)
          if findings.hold.includes?(alert.subject)
            @streaks.delete(streak_key)
            next
          end
          host_id = alert.host_id
          next if scope && host_id && !scope.includes?(host_id)
          streak = (@streaks[streak_key]? || 0) + 1
          if streak >= clear_after
            @streaks.delete(streak_key)
            Alerts.resolve(rule_key, alert.subject)
          else
            @streaks[streak_key] = streak
          end
        end
      end
    end
  end
end
