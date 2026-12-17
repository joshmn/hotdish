require "./lock_registry"
require "./errors"

module Hotdish
  module VMs
    module Locks
      def self.try_hold(host_id : Int64, name : String) : Bool
        Hotdish.application.vm_locks.try_hold(host_id, name)
      end

      def self.claim(host_id : Int64, name : String) : Nil
        Hotdish.application.vm_locks.claim(host_id, name)
      end

      def self.release(host_id : Int64, name : String) : Nil
        Hotdish.application.vm_locks.release(host_id, name)
      end

      def self.busy?(host_id : Int64, name : String) : Bool
        Hotdish.application.vm_locks.busy?(host_id, name)
      end

      def self.reset! : Nil
        Hotdish.application.vm_locks.reset!
      end
    end
  end
end
