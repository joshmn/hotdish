require "./records"

module Hotdish
  module Web
    module DashboardPresenter
      def self.alerts : Array(AlertRow)
        Monitoring::Alerts.firing.map do |alert|
          AlertRow.new(alert.id, alert.rule_key, alert.subject, alert.message, alert.started_at, alert.acknowledged?)
        end
      end
    end
  end
end
