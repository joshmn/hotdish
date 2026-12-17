require "../host"
require "./fake_domain"

module Hotdish
  class FakeHost < Host
    @rescues = {} of String => String

    def rescue_enter(name : String, spec : HostTypes::RescueSpec, reporter : Jobs::Reporter) : String
      domain = fetch(name)
      raise Error.new("#{name} is still running. shut it down before booting the rescue system") if domain.up?
      raise Error.new("the rescue system boots from the #{spec.image.name} image, and that image isn't on #{@name} yet. Refresh images on #{@name}, then try again") if spec.image.path.empty?
      LocalHost::RescueSeed.render(name, spec, "0a1b2c")
      original = @fake.mutex.synchronize { @rescues[name]? } || "<domain type='kvm'><name>#{name}</name></domain>"
      @fake.mutex.synchronize { @rescues[name] = original }
      reporter.phase("preparing the rescue system")
      nap(0.5)
      reporter.phase("switching #{name} to the rescue system")
      reporter.log("#{name} now boots the rescue system. Its own disk is untouched")
      boot_fake_rescue(name, domain, reporter)
      original
    end

    def rescue_boot(name : String, spec : HostTypes::RescueSpec, reporter : Jobs::Reporter) : Nil
      domain = fetch(name)
      raise Error.new("#{name} isn't in rescue mode on #{@name}") unless rescue?(name)
      if domain.up?
        reporter.log("the rescue system is already running with #{name}'s disk attached")
        return
      end
      boot_fake_rescue(name, domain, reporter)
    end

    def rescue_leave(name : String, domain_xml : String?, start : Bool, reporter : Jobs::Reporter) : Nil
      domain = fetch(name)
      if rescue?(name) && domain.up?
        reporter.phase("shutting down the rescue system")
        domain.state = HostTypes::DomainState::ShutOff
        domain.console << "[   99.000000] reboot: Power down\r\n"
      end
      @fake.mutex.synchronize { @rescues.delete(name) }
      reporter.log("removed the rescue system. #{name} boots from its own disk again")
      if start
        reporter.phase("starting #{name}")
        power(name, HostTypes::PowerAction::Start)
      end
    end

    def rescue?(name : String) : Bool
      @fake.mutex.synchronize { @rescues.has_key?(name) }
    end

    private def boot_fake_rescue(name : String, domain : FakeDomain, reporter : Jobs::Reporter) : Nil
      reporter.phase("starting the rescue system")
      domain.state = HostTypes::DomainState::Running
      domain.console << "[    0.000000] Booting Linux on physical CPU 0x0000000000\r\n[    9.100000] cloud-init[650]: #{LocalHost::RESCUE_MARKER}0a1b2c\r\n#{LocalHost::RescueSeed.hostname(name)} login: \r\n"
      nap(0.5)
      reporter.log("the rescue system is up")
      reporter.log("attached #{name}'s own disk to the rescue system as /dev/#{LocalHost::RESCUE_TARGET}")
    end
  end
end
