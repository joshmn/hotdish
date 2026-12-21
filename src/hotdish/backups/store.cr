require "./drill_repository"
require "./schedule_repository"
require "./chain_link"
require "./backup_repository"
require "json"
require "./backups"
require "./backup"
require "./schedule"
require "./drill"
require "./due"
require "./manifest"
require "./naming"
require "./chain"

module Hotdish
  module Backups
    module Store
      def self.backup(id : Int64) : Backup?
        BackupRepository.new.backup(id)
      end

      def self.backups_for(vm_id : Int64, limit : Int32 = 100, include_pruned : Bool = false) : Array(Backup)
        BackupRepository.new.backups_for(vm_id, limit, include_pruned)
      end

      def self.database_backups(limit : Int32 = 20) : Array(Backup)
        BackupRepository.new.database_backups(limit)
      end

      def self.succeeded(vm_id : Int64) : Array(Backup)
        BackupRepository.new.succeeded(vm_id)
      end

      def self.latest_success(vm_id : Int64) : Backup?
        BackupRepository.new.latest_success(vm_id)
      end

      def self.latest(vm_id : Int64) : Backup?
        BackupRepository.new.latest(vm_id)
      end

      def self.first_success_at(vm_id : Int64) : Int64?
        BackupRepository.new.first_success_at(vm_id)
      end

      def self.database_runs_since(since : Int64) : Array(Due::Run)
        BackupRepository.new.database_runs_since(since)
      end

      def self.running_drills? : Bool
        DrillRepository.new.running_drills?
      end

      def self.running_backup?(vm_id : Int64) : Bool
        BackupRepository.new.running_backup?(vm_id)
      end

      def self.runs_since(vm_id : Int64, since : Int64) : Array(Due::Run)
        BackupRepository.new.runs_since(vm_id, since)
      end

      def self.insert_backup(host_id : Int64, vm_id : Int64?, vm_name : String, kind : String, object_prefix : String, targets : Array(HostTypes::BackupTarget) = [] of HostTypes::BackupTarget) : Int64
        BackupRepository.new.insert_backup(host_id, vm_id, vm_name, kind, object_prefix, targets)
      end

      def self.begin_backup(host_id : Int64, vm_id : Int64, vm_name : String, kind : String, base_prefix : String, now : Time, targets : Array(HostTypes::BackupTarget) = [] of HostTypes::BackupTarget) : {Int64, String}?
        BackupRepository.new.begin_backup(host_id, vm_id, vm_name, kind, base_prefix, now, targets)
      end

      def self.chain_of(backup : Backup, limit : Int32 = 200) : Array(Backup)?
        ChainLink.new.chain_of(backup, limit)
      end

      def self.dependents(backup_id : Int64) : Array(Backup)
        ChainLink.new.dependents(backup_id)
      end

      def self.parents_for(vm_id : Int64) : Hash(Int64, Int64?)
        ChainLink.new.parents_for(vm_id)
      end

      def self.running_parent_ids(vm_id : Int64) : Array(Int64)
        ChainLink.new.running_parent_ids(vm_id)
      end

      def self.reading_ids(vm_id : Int64) : Array(Int64)
        ChainLink.new.reading_ids(vm_id)
      end

      def self.in_use?(backup_id : Int64) : Bool
        ChainLink.new.in_use?(backup_id)
      end

      def self.deleting?(backup_id : Int64) : Bool
        ChainLink.new.deleting?(backup_id)
      end

      def self.plan_parent(backup_id : Int64, parent_prefix : String?) : Nil
        ChainLink.new.plan_parent(backup_id, parent_prefix)
      end

      def self.link(id : Int64) : Bool
        ChainLink.new.link(id)
      end

      def self.attach_job(backup_id : Int64, job_id : Int64) : Nil
        BackupRepository.new.attach_job(backup_id, job_id)
      end

      def self.succeed_backup(id : Int64, result : HostTypes::BackupResult) : Bool
        BackupRepository.new.succeed_backup(id, result)
      end

      def self.fail_backup(id : Int64, status : String, error : String?) : Nil
        BackupRepository.new.fail_backup(id, status, error)
      end

      def self.mark_pruned(id : Int64) : Nil
        BackupRepository.new.mark_pruned(id)
      end

      def self.mark_pruned_by_prefix(prefix : String) : Nil
        BackupRepository.new.mark_pruned_by_prefix(prefix)
      end

      def self.backup_for_job(job_id : Int64) : Backup?
        BackupRepository.new.backup_for_job(job_id)
      end

      def self.backup_for_prefix(prefix : String) : Backup?
        BackupRepository.new.backup_for_prefix(prefix)
      end

      def self.apply_late_result(id : Int64, result : HostTypes::BackupResult) : Bool
        BackupRepository.new.apply_late_result(id, result)
      end

      def self.insert_agent_backup(host_id : Int64, vm_id : Int64, vm_name : String, job_id : Int64, status : String, prefix : String, result : HostTypes::BackupResult?, error : String?, started_at : Int64, finished_at : Int64) : Int64?
        BackupRepository.new.insert_agent_backup(host_id, vm_id, vm_name, job_id, status, prefix, result, error, started_at, finished_at)
      end

      def self.drill(id : Int64) : Drill?
        DrillRepository.new.drill(id)
      end

      def self.drill_for_job(job_id : Int64) : Drill?
        DrillRepository.new.drill_for_job(job_id)
      end

      def self.insert_agent_drill(vm_id : Int64, backup_id : Int64?, job_id : Int64, status : String, error : String?, started_at : Int64, finished_at : Int64) : Int64?
        DrillRepository.new.insert_agent_drill(vm_id, backup_id, job_id, status, error, started_at, finished_at)
      end

      def self.running_backups : Array(Backup)
        BackupRepository.new.running_backups
      end

      def self.recover_backup(id : Int64, result : HostTypes::BackupResult) : Bool
        BackupRepository.new.recover_backup(id, result)
      end

      def self.interrupted_drills : Nil
        DrillRepository.new.interrupted_drills
      end

      def self.waiting_backup?(vm_id : Int64) : Bool
        BackupRepository.new.waiting_backup?(vm_id)
      end

      def self.schedule(vm_id : Int64) : Schedule
        ScheduleRepository.new.schedule(vm_id)
      end

      def self.schedule_changed_at(vm_id : Int64) : Int64?
        ScheduleRepository.new.schedule_changed_at(vm_id)
      end

      def self.save_schedule(schedule : Schedule) : Nil
        ScheduleRepository.new.save_schedule(schedule)
      end

      def self.default_timing_changed : Nil
        ScheduleRepository.new.default_timing_changed
      end

      def self.defaults_changed(keys : Enumerable(String)) : Nil
        ScheduleRepository.new.defaults_changed(keys)
      end

      def self.vms_using_defaults : Int64
        ScheduleRepository.new.vms_using_defaults
      end

      def self.stored_bytes(vm_id : Int64) : Int64
        BackupRepository.new.stored_bytes(vm_id)
      end

      def self.total_stored_bytes : Int64
        BackupRepository.new.total_stored_bytes
      end

      def self.insert_drill(vm_id : Int64, backup_id : Int64?, status : String = "running", error : String? = nil) : Int64
        DrillRepository.new.insert_drill(vm_id, backup_id, status, error)
      end

      def self.attach_drill_job(id : Int64, job_id : Int64) : Nil
        DrillRepository.new.attach_drill_job(id, job_id)
      end

      def self.finish_drill(id : Int64, status : String, error : String?) : Nil
        DrillRepository.new.finish_drill(id, status, error)
      end

      def self.drills(vm_id : Int64, limit : Int32 = 20) : Array(Drill)
        DrillRepository.new.drills(vm_id, limit)
      end

      def self.last_drill(vm_id : Int64, statuses : Array(String)? = nil) : Drill?
        DrillRepository.new.last_drill(vm_id, statuses)
      end

      def self.running_drill?(vm_id : Int64) : Bool
        DrillRepository.new.running_drill?(vm_id)
      end

      def self.alert_threshold(key : String, default : Float64) : Float64
        Hotdish.db.reader.query_one?("SELECT threshold FROM alert_rules WHERE key = ?", key, as: Float64?) || default
      end
    end
  end
end
