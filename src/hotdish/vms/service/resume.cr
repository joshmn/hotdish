require "../recovery/provisioned_vm"
require "../recovery/resume_create"
require "../recovery/resume_reinstall"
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
        Recovery::ResumeCreate.new(job, reporter, outcome).call
      end

      def self.resume_reinstall(job : Jobs::Job, reporter : Jobs::Reporter, outcome : Jobs::Resume::Outcome) : Nil
        Recovery::ResumeReinstall.new(job, reporter, outcome).call
      end

      def self.status_before_reinstall(job : Jobs::Job) : String
        job.text_params["was"]? == "failed" ? "failed" : "ready"
      end
    end
  end
end
