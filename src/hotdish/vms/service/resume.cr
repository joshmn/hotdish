require "../service"
require "./reinstall"
require "./guest"
require "./import"

module Hotdish
  module VMs
    module Service
      def self.install_resumers : Nil
        claim = ->(job : Jobs::Job) { job.vm_name.try { |name| Locks.claim(job.host_id, name) }; nil }
        release = ->(job : Jobs::Job) { job.vm_name.try { |name| Locks.release(job.host_id, name) }; nil }
        create = ->(job : Jobs::Job, reporter : Jobs::DatabaseReporter, outcome : Jobs::Resume::Outcome) { resume_create(job, reporter, outcome) }
        reinstall = ->(job : Jobs::Job, reporter : Jobs::DatabaseReporter, outcome : Jobs::Resume::Outcome) { resume_reinstall(job, reporter, outcome) }
        Jobs::Resume.register("vm.create", Jobs::Resume::Handler.new(["provision"], create, claim, release))
        Jobs::Resume.register("vm.reinstall", Jobs::Resume::Handler.new(["provision"], reinstall, claim, release))
        import = ->(job : Jobs::Job, reporter : Jobs::DatabaseReporter, outcome : Jobs::Resume::Outcome) { resume_import(job, reporter, outcome) }
        claim_all = ->(job : Jobs::Job) { import_names(job).each { |name| Locks.claim(job.host_id, name) }; nil }
        release_all = ->(job : Jobs::Job) { import_names(job).each { |name| Locks.release(job.host_id, name) }; nil }
        Jobs::Resume.register("vm.import", Jobs::Resume::Handler.new(["import_domain"], import, claim_all, release_all))
      end

      def self.resume_create(job : Jobs::Job, reporter : Jobs::Reporter, outcome : Jobs::Resume::Outcome) : Nil
        vm = resumed_vm(job)
        params = job_params(job)
        actor = job.audit_actor
        address = IpPool.address_for(vm.id)
        complete_create(vm.id, vm.name, address.try(&.id), address.try(&.address) || params["address"]? || "", actor, reporter) do
          uuid = provisioned_uuid(outcome, vm)
          host = host_for(vm)
          Networking.network_spec_for(vm.id, vm.mac, bridge_for(host)).try { |network| after_provision(host, vm.id, network, reporter) }
          uuid
        end
        networks = (params["private_network_ids"]? || "").split(',').compact_map(&.to_i64?).compact_map { |id| PrivateNetworks::Repo.find?(id) }
        join_private_networks(vm.id, networks, actor, reporter)
      end

      def self.resume_reinstall(job : Jobs::Job, reporter : Jobs::Reporter, outcome : Jobs::Resume::Outcome) : Nil
        vm = resumed_vm(job)
        params = job_params(job)
        actor = job.audit_actor
        complete_reinstall(host_for(vm), vm, params["image"]? || "", params["address"]? || IpPool.address_for(vm.id).try(&.address) || "", actor, reporter) do
          provisioned_uuid(outcome, vm)
        end
      end

      def self.status_before_reinstall(job : Jobs::Job) : String
        job_params(job)["was"]? == "failed" ? "failed" : "ready"
      end

      private def self.resumed_vm(job : Jobs::Job) : VM
        vm_id = job.vm_id || raise Error.new("the VM for this job no longer exists")
        Repo.find?(vm_id) || raise Error.new("the VM for this job no longer exists")
      end

      private def self.provisioned_uuid(outcome : Jobs::Resume::Outcome, vm : VM) : String
        outcome.value!.as_s? || raise Error.new("the host sent back something unexpected for #{vm.name}")
      end

      private def self.job_params(job : Jobs::Job) : Hash(String, String)
        parsed = JSON.parse(job.params).as_h? || return {} of String => String
        parsed.compact_map { |key, value| value.as_s?.try { |text| {key, text} } }.to_h
      rescue JSON::ParseException
        {} of String => String
      end
    end
  end
end
