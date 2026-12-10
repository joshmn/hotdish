require "../../firewalls"

module Hotdish
  module Web
    module Forms
      record FirewallRule, protocol : String, ports : String, source_kind : String, cidr : String, note : String do
        def self.from(rule : Hotdish::Firewalls::Rule) : FirewallRule
          new(rule.protocol, rule.ports_text, rule.source_kind, rule.cidr, rule.note)
        end

        def input : Hotdish::Firewalls::RuleInput
          Hotdish::Firewalls::RuleInput.new(protocol, ports, source_kind == "custom" ? (cidr.presence || "custom") : source_kind, note)
        end
      end
    end
  end
end
