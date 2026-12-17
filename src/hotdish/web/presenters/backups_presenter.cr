require "./backups_presenter/backups_tab"
require "./backups_presenter/backup_chains"
require "./backups_presenter/restore_estimates"
require "./backups_presenter/restore_time"
require "./backups_presenter/restore_listing"
require "./backups_presenter/restore_options"
require "./backups_presenter/backup_index"
require "./backups_presenter/schedule_text"
require "./backups_presenter/schedule_paths"

require "./backups_presenter/totals"
require "./backups_presenter/index_row"
require "./backups_presenter/free_ip"
require "./backups_presenter/deleted_group"
require "./backups_presenter/listing"
require "./backups_presenter/restore_day"
require "./backups_presenter/restore_point"
require "./backups_presenter/restore_panel"
require "./backups_presenter/restore_target"
require "./backups_presenter/host_choice"
require "./backups_presenter/tab"
require "./backups_presenter/item"
require "./backups_presenter/estimate"
require "./backups_presenter/host_rate"
require "./backups_presenter/chain_info"
require "./backups_presenter/readiness"
require "json"
require "uri"
require "set"
require "../../backups/service"
require "../../backups/retention"
require "../../vms/move"
require "../../jobs/runner"
require "../helpers"
require "./snapshots_presenter"
require "./vm_presenter"

module Hotdish
  module Web
    module Presenters
      module BackupsPresenter
        extend Helpers

        alias BK = ::Hotdish::Backups

        NAME_LIMIT      = ::Hotdish::VMs::Names::LIMIT
        RESTORE_SUFFIX  = "-restored"
        RECENT_LIMIT    =  20
        ADDRESS_LIMIT   = 512
        SHOWS           = {"all", "backups", "snapshots"}
        RATE_SAMPLES    = 10
        MEASURED_SPREAD = {0.8, 1.5}
        ASSUMED_SPREAD  = {0.5, 1.5}

        def self.tab(vm : ::Hotdish::VMs::VM, address_limit : Int32) : Tab
          BackupsTab.new.tab(vm, address_limit)
        end

        def self.restore_hosts : Array(HostChoice)
          RestoreOptions.new.restore_hosts
        end

        def self.free_addresses(host_ids : Array(Int64), limit : Int32) : {Array(FreeIp), Bool}
          RestoreOptions.new.free_addresses(host_ids, limit)
        end

        def self.readiness(host_id : Int64? = nil) : Readiness
          BackupsTab.new.readiness(host_id)
        end

        def self.key_present? : Bool
          BackupsTab.new.key_present?
        end

        def self.items(vm_id : Int64) : Array(Item)
          BackupsTab.new.items(vm_id)
        end

        def self.chain_infos(backups : Array(BK::Backup)) : Hash(Int64, ChainInfo)
          BackupChains.new.chain_infos(backups)
        end

        def self.host_rate(host_id : Int64) : HostRate
          RestoreEstimates.new.host_rate(host_id)
        end

        def self.median(values : Array(Float64)) : Float64
          RestoreEstimates.new.median(values)
        end

        def self.estimate(bytes : Int64, rate : HostRate) : Estimate
          RestoreEstimates.new.estimate(bytes, rate)
        end

        def self.restore_estimate(host_id : Int64, bytes : Int64) : Estimate
          RestoreEstimates.new.restore_estimate(host_id, bytes)
        end

        def self.estimate_sentence(bytes : Int64, host_name : String, estimate : Estimate) : String
          RestoreEstimates.new.estimate_sentence(bytes, host_name, estimate)
        end

        def self.age_text(seconds : Int) : String
          RestoreTime.new.age_text(seconds)
        end

        def self.day_label(at : Int64, now : Time = Time.local, location : Time::Location = Time::Location.local) : String
          RestoreTime.new.day_label(at, now, location)
        end

        def self.when_label(at : Int64, now : Time = Time.local, location : Time::Location = Time::Location.local) : String
          RestoreTime.new.when_label(at, now, location)
        end

        def self.time_label(at : Int64, location : Time::Location = Time::Location.local) : String
          RestoreTime.new.time_label(at, location)
        end

        RETRY_WINDOW = 6_i64 * 3600
        TRIES        = {2 => "second", 3 => "third", 4 => "fourth"}

        def self.retry_notes(items : Array(Item), location : Time::Location = Time::Location.local) : {Hash(Int64, String), Set(Int64)}
          BackupsTab.new.retry_notes(items, location)
        end

        def self.default_host(hosts : Array(HostChoice), *preferred : Int64?) : Int64
          available = hosts.select(&.available?)
          preferred.each do |wanted|
            next unless wanted
            return wanted if available.any? { |choice| choice.id == wanted }
          end
          available.first?.try(&.id) || preferred.to_a.compact.first? || 0_i64
        end

        def self.restore_target(backup : BK::Backup, chain : ChainInfo?, hosts : Array(HostChoice), rates : Hash(Int64, HostRate), now : Time = Time.local, fallback_host : Int64? = nil) : RestoreTarget
          RestoreOptions.new.restore_target(backup, chain, hosts, rates, now, fallback_host)
        end

        def self.show_filter(raw : String?) : String
          RestoreListing.new.show_filter(raw)
        end

        def self.restore_points(items : Array(Item), rows : Array(SnapshotsPresenter::Row)) : Array(RestorePoint)
          RestoreListing.new.restore_points(items, rows)
        end

        def self.listing(items : Array(Item), rows : Array(SnapshotsPresenter::Row), show : String? = nil, expanded : Bool = false, now : Time = Time.local, location : Time::Location = Time::Location.local, limit : Int32 = RECENT_LIMIT) : Listing
          RestoreListing.new.listing(items, rows, show, expanded, now, location, limit)
        end

        def self.keep_note(item : Item, buckets : Hash(Int64, Array(String)), schedule : BK::Schedule, now : Time = Time.local, location : Time::Location = Time::Location.local) : String?
          RestoreListing.new.keep_note(item, buckets, schedule, now, location)
        end

        def self.keeping_text(schedule : BK::Schedule) : String
          RestoreListing.new.keeping_text(schedule)
        end

        def self.timing_short(schedule : BK::Schedule) : String
          RestoreListing.new.timing_short(schedule)
        end

        def self.drill_summary(drill : BK::Drill?) : {String, String}
          RestoreListing.new.drill_summary(drill)
        end

        def self.snapshot_text(row : SnapshotsPresenter::Row, taker : String? = nil, host : String? = nil) : {String, String}
          RestoreListing.new.snapshot_text(row, taker, host)
        end

        def self.deleted_groups : Array(DeletedGroup)
          BackupIndex.new.deleted_groups
        end

        def self.panel_for(backup : BK::Backup, now : Time = Time.local) : RestorePanel
          RestoreOptions.new.panel_for(backup, now)
        end

        def self.job_kind(job : ::Hotdish::Jobs::Job) : String?
          BackupIndex.new.job_kind(job)
        end

        def self.restore_name(vm_name : String) : String
          RestoreOptions.new.restore_name(vm_name)
        end

        def self.name_taken?(name : String) : Bool
          RestoreOptions.new.name_taken?(name)
        end

        def self.index_rows : Array(IndexRow)
          BackupIndex.new.index_rows
        end

        def self.totals : Totals
          BackupIndex.new.totals
        end

        def self.destination : String?
          BackupIndex.new.destination
        end

        def self.timing_text(schedule : BK::Schedule) : String
          ScheduleText.new.timing_text(schedule)
        end

        def self.retention_text(schedule : BK::Schedule) : String
          ScheduleText.new.retention_text(schedule)
        end

        def self.count_text(count : Int32, unit : String) : String
          ScheduleText.new.count_text(count, unit)
        end

        def self.size_text(schedule : BK::Schedule, stored : Int64? = nil) : String
          ScheduleText.new.size_text(schedule, stored)
        end

        record Group, key : String, label : String, text : String, uses_defaults : Bool

        def self.schedule_groups(schedule : BK::Schedule, stored : Int64? = nil) : Array(Group)
          ScheduleText.new.schedule_groups(schedule, stored)
        end

        def self.needs_text(chain : ChainInfo) : String
          ScheduleText.new.needs_text(chain)
        end

        def self.full_every_text(schedule : BK::Schedule) : String
          ScheduleText.new.full_every_text(schedule)
        end

        def self.copy_text(schedule : BK::Schedule) : String
          ScheduleText.new.copy_text(schedule)
        end

        def self.drill_text(schedule : BK::Schedule) : String
          ScheduleText.new.drill_text(schedule)
        end

        def self.sentence(message : String?, fallback : String) : String
          ScheduleText.new.sentence(message, fallback)
        end

        def self.vm_tab_path(name : String) : String
          SchedulePaths.new.vm_tab_path(name)
        end

        def self.schedule_anchor(name : String) : String
          SchedulePaths.new.schedule_anchor(name)
        end

        def self.schedule_path(name : String) : String
          SchedulePaths.new.schedule_path(name)
        end
      end
    end
  end
end
