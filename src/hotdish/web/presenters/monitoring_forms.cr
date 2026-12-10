require "../../monitoring/monitoring"

module Hotdish
  module Web
    module Presenters
      record MonitoringRule,
        rule : Monitoring::Rule,
        threshold : String,
        duration : String,
        enabled : Bool,
        has_threshold : Bool,
        has_duration : Bool,
        unit : String,
        minimum : Int64? do
        def self.build(rule : Monitoring::Rule, form : Hash(String, String)) : self
          threshold = form["threshold_#{rule.key}"]? || rule.threshold.try { |value| Monitoring.number_text(value) } || ""
          duration = form["duration_#{rule.key}"]? || rule.duration_seconds.to_s
          enabled = form.empty? ? rule.enabled : form.has_key?("enabled_#{rule.key}")
          new(rule, threshold, duration, enabled, Monitoring::Rules.has_threshold?(rule), Monitoring::Rules.has_duration?(rule), Monitoring::Rules::UNITS[rule.key]? || "", rule.key == "host_offline" ? Checkins.least_offline_seconds : nil)
        end
      end

      record MonitoringCheckForm, vm : String, kind : String, target : String, expected : String, interval : String do
        def self.build(form : Hash(String, String), check : Monitoring::Check? = nil) : self
          new(form["vm_id"]? || check.try(&.vm_id.to_s) || "", form["kind"]? || check.try(&.kind) || "http", form["target"]? || check.try(&.target) || "", form["expected_status"]? || check.try { |item| item.expected_status.try(&.to_s) } || "", form["interval_seconds"]? || check.try(&.interval_seconds.to_s) || "60")
        end
      end

      record MonitoringChannel, channel : Monitoring::AlertChannel, target : String do
        def self.build(channel : Monitoring::AlertChannel) : self
          target = if channel.email?
                     channel.recipients.empty? ? "SMTP recipients from Integrations" : channel.recipients.join(", ")
                   else
                     URI.parse(channel.target).host || "webhook"
                   end
          new(channel, target)
        end
      end
    end
  end
end
