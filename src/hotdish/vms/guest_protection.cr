module Hotdish
  module VMs
    class GuestProtection
      def settle_take_network(vm : VM, job : Jobs::Job, reporter : Jobs::Reporter) : Nil
        host = Hosts.get(job.host_id)
        if GuestNetwork.managed?(vm.id)
          protect(host, vm, reporter)
          Firewalls::Service.after_create(vm.id, reporter)
          reporter.log("hot dish already ran #{vm.name}'s network settings, so it locked its traffic to its addresses again")
          return
        end
        return unless Jobs.phases(job.id).any?(&.phase.starts_with?("switching"))
        profile = GuestOs.profile_for(vm) || return
        dir = File.dirname(GuestOs.config_path(profile))
        unless host.domain(vm.name).try(&.state.up?) && host.agent_ping(vm.name)
          reporter.log("#{vm.name} isn't running or its guest agent isn't answering, so its old network settings stay in #{dir}.hotdish-backup inside it. Take over its network again once it's running")
          return
        end
        result = host.exec(vm.name, ["/bin/sh", "-c", GuestScripts::NetworkMigration::PUT_BACK, "hotdish", dir], nil, 30.seconds)
        raise Error.new(result.stderr.strip.presence || "exit #{result.exit_code}") unless result.success?
        return unless result.stdout.includes?("restored")
        applied = GuestOs.apply_main(host, vm, profile, Service.netplan_timeout)
        raise Error.new(applied.stderr.strip.presence || "exit #{applied.exit_code}") unless applied.timed_out || applied.success?
        reporter.log("put #{vm.name}'s old network settings back, take over its network again to retry")
      rescue error : Error | Host::Error
        reporter.log("couldn't put #{vm.name}'s old network settings back: #{error.message}. They're in #{dir}.hotdish-backup inside it")
      end

      def protect(host : Host, vm : VM, reporter : Jobs::Reporter) : Nil
        if GuestNetwork.managed?(vm.id)
          addresses = IpPool.addresses_for(vm.id).map(&.address)
          guest_step(vm.name, "lock its traffic to its addresses", reporter) { host.set_ip_filter(vm.name, vm.mac, addresses) }
        end
        limits = Limits.for(vm.id)
        guest_step(vm.name, "apply your speed limits", reporter) { host.set_vm_limits(vm.name, vm.mac, limits) } if host.sets_vm_limits? && !limits.none?
      end

      def guest_step(name : String, what : String, reporter : Jobs::Reporter, & : -> _) : Nil
        yield
      rescue error : Error | Host::Error
        reporter.log("couldn't #{what} on #{name}, do it by hand: #{error.message}")
      end
    end
  end
end
