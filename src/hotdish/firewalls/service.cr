require "./commands/create"
require "./commands/update"
require "./commands/delete"
require "./commands/assign"
require "./commands/retry"
require "./firewall_name"
require "./apply_rules"
require "./apply_jobs"
require "./queries/assignment"
require "../vms/guest_network"
require "../vms/vm"
require "../vms/ip_pool"
require "./errors"
require "./rules"
require "./repo"

module Hotdish
  module Firewalls
    enum Status
      Off
      Applied
      Pending
      Failed
    end

    module Service
      def self.create(name : String, inputs : Array(RuleInput), actor : Audit::Actor) : Firewall
        Commands::Create.new(name, inputs, actor).call
      end

      def self.update(id : Int64, name : String, inputs : Array(RuleInput), actor : Audit::Actor) : {Firewall, Array(Int64)}
        Commands::Update.new(id, name, inputs, actor).call
      end

      def self.delete(id : Int64, actor : Audit::Actor) : Nil
        Commands::Delete.new(id, actor).call
      end

      def self.resolve(ids : Array(Int64)) : Array(Firewall)
        Queries::Assignment.new.resolve(ids)
      end

      def self.assign(vm : VMs::VM, firewall_ids : Array(Int64), actor : Audit::Actor) : Int64
        Commands::Assign.new(vm, firewall_ids, actor).call
      end

      def self.reapply(vms : Array(VMs::VM), actor : Audit::Actor, reason : String, subject : Jobs::Subject? = nil) : Array(Int64)
        ApplyJobs.new.reapply(vms, actor, reason, subject)
      end

      def self.retry(vm : VMs::VM, actor : Audit::Actor) : Int64
        Commands::Retry.new(vm, actor).call
      end

      def self.status(vm_id : Int64) : {Status, String?}
        Queries::Assignment.new.status(vm_id)
      end

      def self.apply(vm : VMs::VM, reporter : Jobs::Reporter, force : Bool = false) : Bool
        ApplyRules.new(vm, reporter, force).call
      end

      def self.after_create(vm_id : Int64, reporter : Jobs::Reporter) : Nil
        ApplyJobs.new.after_create(vm_id, reporter)
      end

      def self.resume(job : Jobs::Job) : Nil
        ApplyJobs.new.resume(job)
      end
    end
  end
end
