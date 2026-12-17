require "../commands/bring_in"
require "../finish_import"
require "../import_inventory"
require "../import_job"
require "../recovery/resume_import"
require "../repository"
require "../guest_scripts/ssh_keys"
require "json"
require "../service"
require "../restarts"
require "./guest"
require "./take_network"
require "../import"
require "../guest_os"
require "../../backups/domain_xml"
require "../../paths"

module Hotdish
  module VMs
    module Service
      record ImportPick, name : String, username : String

      GIB = 1024_i64 * 1024 * 1024

      class_property import_agent_wait : Time::Span = 3.minutes

      def self.bring_in(host_id : Int64, picks : Array(ImportPick), actor : Audit::Actor, restart_at : Time? = nil, now : Time = Time.utc) : Int64
        Commands::BringIn.new(host_id, picks, actor, restart_at, now).call
      end

      def self.resume_import(job : Jobs::Job, reporter : Jobs::Reporter, outcome : Jobs::Resume::Outcome) : Nil
        Recovery::ResumeImport.new.resume_import(job, reporter, outcome)
      end

      def self.settle_import(job : Jobs::Job, reporter : Jobs::Reporter) : Array(String)
        Recovery::ResumeImport.new.settle_import(job, reporter)
      end

      def self.clear_stranded_imports(before : Int64) : Nil
        Recovery::ResumeImport.new.clear_stranded_imports(before)
      end

      def self.import_names(job : Jobs::Job) : Array(String)
        Recovery::ResumeImport.new.import_names(job)
      end

      def self.import_fallback(vm_id : Int64) : String?
        FinishImport.new.import_fallback(vm_id)
      end
    end
  end
end
