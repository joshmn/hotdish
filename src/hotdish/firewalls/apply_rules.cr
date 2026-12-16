module Hotdish
  module Firewalls
    class ApplyRules
      @@host_locks = {} of Int64 => Mutex
      @@mutex = Mutex.new

      def initialize(@vm : VMs::VM, @reporter : Jobs::Reporter, @force : Bool = false)
      end

      def call : Bool
        current = VMs::Repo.find?(@vm.id)
        unless current
          @reporter.log("#{@vm.name} no longer exists, skipping it")
          return true
        end
        desired = Repo.desired(current.id)
        if reason = nothing_to_do(current, desired, @force)
          @reporter.log(reason)
          return true
        end
        host, addresses = target(current)
        push(host, current, addresses, desired, @reporter)
      rescue error : Error
        @reporter.log(error.message.to_s)
        Repo.record_error(@vm.id, error.message.to_s)
        false
      end

      private def nothing_to_do(vm : VMs::VM, desired : Array(HostTypes::FirewallRule)?, force : Bool) : String?
        state = Repo.state(vm.id)
        if desired.nil? && (state.nil? || state.applied.nil?)
          Repo.clear_state(vm.id) if state
          return "#{vm.name} has no firewall, nothing to change"
        end
        return if force || state.nil? || state.error
        "#{vm.name} already has these rules" if state.applied == desired.to_json
      end

      private def target(vm : VMs::VM) : {Host, Array(String)}
        raise Error.new("#{vm.name} isn't ready, so its firewall wasn't changed") unless vm.ready?
        host = Hosts.get?(vm.host_id) || raise Error.new("the host for #{vm.name} isn't connected")
        addresses = VMs::IpPool.addresses_for(vm.id).map(&.address)
        raise Error.new("#{vm.name} has no address, so there's nothing to apply its firewall to") if addresses.empty?
        {host, addresses}
      end

      private def push(host : Host, vm : VMs::VM, addresses : Array(String), desired : Array(HostTypes::FirewallRule)?, reporter : Jobs::Reporter) : Bool
        lock_for(vm.host_id).synchronize { host.set_firewall(vm.name, vm.mac, addresses, desired) }
        Repo.record_applied(vm.id, desired)
        if desired
          reporter.log("applied #{desired.size} inbound #{desired.size == 1 ? "rule" : "rules"} to #{vm.name}, everything else inbound is blocked")
        else
          reporter.log("removed the firewall from #{vm.name}")
        end
        true
      rescue error : Host::Error
        message = error.message || "the host didn't say why"
        reporter.log("couldn't update the firewall on #{vm.name}: #{message}")
        Repo.record_error(vm.id, message)
        false
      end

      private def lock_for(host_id : Int64) : Mutex
        @@mutex.synchronize { @@host_locks[host_id] ||= Mutex.new(:reentrant) }
      end
    end
  end
end
