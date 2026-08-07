require "../host"
require "./fake_domain"

module Hotdish
  class FakeHost < Host
    def vm_features(name : String) : HostTypes::VmFeatures
      domain = fetch(name)
      on = !domain.older_setup
      HostTypes::VmFeatures.new(discard: on, rng: on, cpu_weight: on, running: domain.up?, pending_restart: domain.up? && domain.setup_pending)
    end

    def enable_vm_features(name : String) : HostTypes::VmFeatures
      domain = fetch(name)
      if domain.older_setup
        domain.older_setup = false
        domain.setup_pending = domain.up?
      end
      vm_features(name)
    end

    def sets_vm_limits? : Bool
      true
    end

    def set_vm_limits(name : String, mac : String, limits : HostTypes::VmLimits) : Nil
      domain = fetch(name)
      raise Error.new("#{name} has no network interface with MAC #{mac}") unless domain.mac == mac.downcase
      domain.limits = limits
    end

    def vm_limits(name : String) : HostTypes::VmLimits
      fetch(name).limits
    end

    def make_older_setup(name : String) : Nil
      fetch(name).older_setup = true
    end
  end
end
