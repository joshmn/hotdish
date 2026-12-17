require "./database"
require "./secret_box"
require "./hosts"
require "./jobs/runner"
require "./vms/lock_registry"
require "./host_locks"

module Hotdish
  class Application
    property! db : Database
    property! agent_db : Database
    property! secret_box : SecretBox

    getter hosts = Hosts::Registry.new
    getter jobs = Jobs::Runner.new
    getter resumers = Jobs::Resume::Registry.new
    getter slots = Jobs::Slots::Registry.new
    getter vm_locks = VMs::LockRegistry.new
    getter capacity_lock = Mutex.new
    getter vlan_locks = HostLocks.new
    getter firewall_locks = HostLocks.new(:reentrant)
    getter stopping = Atomic(Bool).new(false)

    @shutdown_lock = Mutex.new
    @shutdown_done = false

    def shutdown(& : ->) : Nil
      @shutdown_lock.synchronize do
        unless @shutdown_done
          @shutdown_done = true
          yield
        end
      end
    end
  end

  class_getter application = Application.new
end
