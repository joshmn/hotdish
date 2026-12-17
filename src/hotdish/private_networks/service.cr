require "./commands/create"
require "./commands/join"
require "./commands/leave"
require "./commands/delete"
require "./join_requirements"
require "./join_recovery"
require "./guest_access"
require "./reservations"
require "../mac_address"
require "../vms/vm"
require "./errors"
require "./repo"
require "./netplan"
require "./guest_config"
require "../vms/guest_os"

module Hotdish
  module PrivateNetworks
    module Service
      NAME_PATTERN  = /\A[a-z][a-z0-9-]{0,30}\z/
      FIRST_HOST    =  10
      LAST_HOST     = 254
      APPLY_TIMEOUT = 45.seconds

      ALLOW_SCRIPT = GuestNet::Scripts::UFW_ALLOW
      DENY_SCRIPT  = GuestNet::Scripts::UFW_DENY

      def self.create(host_id : Int64, name : String, actor : Audit::Actor) : Network
        Commands::Create.new(host_id, name, actor).call
      end

      def self.join(network : Network, vm : VMs::VM, actor : Audit::Actor) : Int64
        Commands::Join.new(network, vm, actor).call
      end

      def self.leave(network : Network, vm : VMs::VM, actor : Audit::Actor) : Int64
        Commands::Leave.new(network, vm, actor).call
      end

      def self.delete(network : Network, actor : Audit::Actor) : Int64
        Commands::Delete.new(network, actor).call
      end

      def self.check_joinable!(host : Host, network : Network, vm : VMs::VM) : Nil
        JoinRequirements.new.check_joinable!(host, network, vm)
      end

      def self.settle_join(vm : VMs::VM, job : Jobs::Job, reporter : Jobs::Reporter) : Nil
        JoinRecovery.new.settle_join(vm, job, reporter)
      end
    end
  end
end
