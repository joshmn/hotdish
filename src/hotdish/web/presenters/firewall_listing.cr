require "../../firewalls"

module Hotdish
  module Web
    module Presenters
      record FirewallListing, firewall : Hotdish::Firewalls::Firewall, rules : Array(Hotdish::Firewalls::Rule), vms : Array(Hotdish::VMs::VM)
    end
  end
end
