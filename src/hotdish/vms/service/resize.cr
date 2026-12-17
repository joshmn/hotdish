require "../commands/resize"
require "../restart_job"
require "../shutdown_wait"
require "../service"
require "../../backups/chain_reset"
require "../pending"
require "./import"

module Hotdish
  module VMs
    module Service
      def self.resize(vm : VM, vcpus : Int32?, ram_mb : Int64?, disk_gb : Int64?, restart : Bool, actor : Audit::Actor) : Int64?
        Commands::Resize.new(vm, vcpus, ram_mb, disk_gb, restart, actor).call
      end

      def self.enqueue_restart(host : Host, vm : VM, actor : Audit::Actor, reason : String, extra : Hash(String, String) = {} of String => String) : Int64
        RestartJob.new.enqueue_restart(host, vm, actor, reason, extra)
      end

      def self.settle_restart(vm : VM, job : Jobs::Job, reporter : Jobs::Reporter) : Nil
        RestartJob.new.settle_restart(vm, job, reporter)
      end
    end
  end
end
