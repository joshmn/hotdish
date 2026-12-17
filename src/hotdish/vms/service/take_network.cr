require "../commands/take_network"
require "../guest_protection"
require "../switch_guest_network"
require "../service"
require "../guest_network"
require "../guest_os"
require "../guest_scripts/network_migration"
require "../limits"
require "../../private_networks"
require "../../firewalls"
require "./guest"

module Hotdish
  module VMs
    module Service
      GATEWAY_TRIES = 5

      def self.take_network(vm : VM, actor : Audit::Actor) : Int64
        Commands::TakeNetwork.new(vm, actor).call
      end

      def self.settle_take_network(vm : VM, job : Jobs::Job, reporter : Jobs::Reporter) : Nil
        GuestProtection.new.settle_take_network(vm, job, reporter)
      end
    end
  end
end
