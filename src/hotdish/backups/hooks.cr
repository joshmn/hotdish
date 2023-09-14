require "./backups"

module Hotdish
  module Backups
    module Hooks
      class_property alert : Proc(String, String, String, Nil) = ->(rule_key : String, subject : String, message : String) { Monitoring::Alerts.fire(rule_key, subject, message) }
    end
  end
end
