require "./vm_presenter/paths"
require "./vm_presenter/sizes"
require "./vm_presenter/operating_systems"
require "./vm_presenter/listing"
require "./vm_presenter/vm_json"
require "./vm_presenter/charts"
require "./vm_presenter/activity"
require "./vm_presenter/protection"
require "./vm_presenter/configuration"
require "./vm_presenter/restart_time"
require "./vm_presenter/networking"
require "./vm_presenter/page_builder"

require "./sentence"
require "uri"
require "http/params"
require "./records"
require "./vm_page"
require "./job_text"
require "./activity_text"
require "./job_subjects"
require "./snapshots_presenter"
require "./bandwidth_presenter"
require "./disk_use_presenter"
require "../../vms/service"
require "../../vms/systems"
require "../../vms/service/setup"
require "../../vms/service/config"
require "../../vms/pending"
require "../../vms/restarts"
require "../../vms/vm_dns"
require "./upcoming"
require "../../vms/limits"
require "../../vms/rescue"
require "../../vms/disks"
require "../../vms/iso_agent"
require "../../hosts"
require "../../snapshots"
require "../../monitoring/period"

module Hotdish
  module Web
    module Presenters
      module VMPresenter
        TABS = [
          {"overview", "Overview"}, {"monitoring", "Monitoring"}, {"console", "Console"}, {"network", "Network"}, {"protect", "Protect"}, {"settings", "Settings"},
        ]
        SIZE_PRESETS = [
          {"small", "Small", 1, "2G", "20G"}, {"medium", "Medium", 2, "4G", "40G"}, {"large", "Large", 4, "8G", "80G"},
        ]
        ACTIVITY_LIMIT = 10
        JOB_AUDITED    = [
          "vm.create", "vm.created", "vm.reinstalled", "vm.moved", "vm.ran_scripts", "vm.changed_ip", "vm.added_ip", "vm.removed_ip",
          "vm.rescued", "vm.rescue_booted", "vm.rescue_left", "vm.firewall", "vm.firewall.retry", "snapshot.created", "snapshot.create",
          "snapshot.delete", "snapshot.revert", "backup.complete", "backup.restored", "backup.restore",
        ]
        SETTINGS_SECTIONS = [
          {"details", "Details"}, {"resources", "Resources"}, {"access", "Access"}, {"setup", "VM setup"}, {"manage", "Move, reinstall, delete"},
        ]
        MOVED   = {"bandwidth" => {"monitoring", "bandwidth"}}
        RANGES  = Hotdish::Monitoring::Period.keys
        PERIODS = Hotdish::Monitoring::Period.labels.merge({Hotdish::Monitoring::Period::CUSTOM => "Custom range"})
        CHARTS  = [
          {"CPU usage", "percent", [{"CPU", "cpu"}]},
          {"Memory usage", "percent", [{"Memory", "mem"}]},
          {"Network", "bytes_per_second", [{"In", "net_rx"}, {"Out", "net_tx"}]},
          {"Disk", "bytes_per_second", [{"Read", "disk_read"}, {"Write", "disk_write"}]},
        ]
        OVERVIEW_RANGE  = "24h"
        OVERVIEW_RANGES = {"1h" => "1 h", "24h" => "24 h", "7d" => "7 d", "30d" => "30 d", "90d" => "90 d"}
        OVERVIEW_CHARTS = [
          {"CPU", "percent", [{"CPU", "cpu"}]},
          {"Network", "bytes_per_second", [{"out", "net_tx"}, {"in", "net_rx"}]},
        ]
        ADDRESS_LIMIT  = 512
        OUTPUT_SNIPPET = 500

        def self.current_json(vm : Hotdish::VMs::VM) : NamedTuple
          VmJson.new.current_json(vm)
        end

        def self.path(name : String, suffix : String = "") : String
          Paths.new.path(name, suffix)
        end

        def self.tab_keys : Array(String)
          Paths.new.tab_keys
        end

        def self.tab?(tab : String?) : Bool
          Paths.new.tab?(tab)
        end

        def self.tab_path(name : String, tab : String?, section : String? = nil) : String
          Paths.new.tab_path(name, tab, section)
        end

        def self.redirect_for(name : String, tab : String?, section : String?, query : URI::Params) : String?
          Paths.new.redirect_for(name, tab, section, query)
        end

        def self.page_exists?(tab : String?, section : String?) : Bool
          Paths.new.page_exists?(tab, section)
        end

        def self.canonical_path(name : String, tab : String, section : String?, query : URI::Params) : String
          Paths.new.canonical_path(name, tab, section, query)
        end

        record SizeChoice, key : String, label : String, vcpus : Int32, ram : String, disk : String, others : Array(String), group : String do
          def text : String
            "#{vcpus} vCPU, #{ram.chomp("G").chomp("M")} #{ram.ends_with?("M") ? "MB" : "GB"}, #{disk.chomp("G")} GB"
          end

          def option_text : String
            return "#{label}: #{text}" if group == "standard"
            also = case others.size
                   when 0 then ""
                   when 1 then " and #{others.first}"
                   else        " and #{others.size} more"
                   end
            "#{text} (#{label.sub("Same as", "same as")}#{also})"
          end
        end

        def self.size_choices : Array(SizeChoice)
          Sizes.new.size_choices
        end

        def self.size_preset(vcpus : String, ram : String, disk : String, choices : Array(SizeChoice) = size_choices) : String
          Sizes.new.size_preset(vcpus, ram, disk, choices)
        end

        def self.view_match?(row : VmRow, view : String) : Bool
          Paths.new.view_match?(row, view)
        end

        def self.query_match?(row : VmRow, query : String) : Bool
          Paths.new.query_match?(row, query)
        end

        def self.default_backup_text : String
          Sizes.new.default_backup_text
        end

        def self.section_keys : Array(String)
          Paths.new.section_keys
        end

        def self.settings_section(section : String?) : String
          Paths.new.settings_section(section)
        end

        def self.settings_path(name : String, section : String? = nil, anchor : String? = nil) : String
          Paths.new.settings_path(name, section, anchor)
        end

        def self.moved_path(name : String, tab : String, month : String? = nil) : String?
          Paths.new.moved_path(name, tab, month)
        end

        def self.sentence(message : String?) : String
          Sentence.format(message)
        end

        def self.sentence(message : String?, known_names : Set(String)) : String
          Sentence.format(message, known_names)
        end

        def self.sentences(messages : Array(String) | Array(String?)) : Hash(String?, String)
          Sentence.batch(messages)
        end

        def self.host_offline?(host_id : Int64) : Bool
          Listing.new.host_offline?(host_id)
        end

        def self.state(vm : Hotdish::VMs::VM, stats : HostTypes::DomainStats?, moving : Bool? = nil) : String
          Listing.new.state(vm, stats, moving)
        end

        def self.host_rows(with_stats : Bool = false) : Array(HostRow)
          Listing.new.host_rows(with_stats)
        end

        def self.os_label(image : Hotdish::VMs::Image?) : String
          OperatingSystems.new.os_label(image)
        end

        def self.os_labels : Hash(Int64, String)
          OperatingSystems.new.os_labels
        end

        def self.os_json : Array(NamedTuple(id: String, label: String, family: String, family_label: String, version: String, username: String, arches: Array(String), default: Bool, custom: Bool, behaves_like: String))
          OperatingSystems.new.os_json
        end

        def self.os_entry(choice : Hotdish::VMs::Systems::Choice) : NamedTuple(id: String, label: String, family: String, family_label: String, version: String, username: String, arches: Array(String), default: Bool, custom: Bool, behaves_like: String)
          OperatingSystems.new.os_entry(choice)
        end

        def self.image_note(os_label : String, os_id : String?, host_id : Int64?, host_name : String?, cached : Hash(Int64, Array(String))) : String
          OperatingSystems.new.image_note(os_label, os_id, host_id, host_name, cached)
        end

        def self.os_choices(keep : Hotdish::VMs::Image? = nil) : Array(Hotdish::VMs::Systems::Choice)
          OperatingSystems.new.os_choices(keep)
        end

        def self.rows(vms : Array(Hotdish::VMs::VM)) : Array(VmRow)
          Listing.new.rows(vms)
        end

        def self.failed_backup_ids(vm_ids : Array(Int64)) : Set(Int64)
          Listing.new.failed_backup_ids(vm_ids)
        end

        def self.json(row : VmRow) : NamedTuple
          VmJson.new.json(row)
        end

        def self.json_os_label(vm : Hotdish::VMs::VM, image_name : String) : String
          VmJson.new.json_os_label(vm, image_name)
        end

        def self.rescue_json(vm : Hotdish::VMs::VM) : NamedTuple(phase: String, error: String?, started_at: Int64, started_by: String, disk: String)?
          VmJson.new.rescue_json(vm)
        end

        def self.free_addresses(host_id : Int64?, same_vlan : Hotdish::VMs::IpPool::VlanMatch = Hotdish::VMs::IpPool::VlanMatch.any) : {Array(FreeAddress), Bool}
          Listing.new.free_addresses(host_id, same_vlan)
        end

        def self.series(vm : Hotdish::VMs::VM, metrics : Array(String), span : Time::Span) : Array(Float64)
          Charts.new.series(vm, metrics, span)
        end

        def self.sparks(vm : Hotdish::VMs::VM) : Array(Spark)
          Charts.new.sparks(vm)
        end

        def self.period_params(range : String, from : Int64? = nil, to : Int64? = nil) : Hash(String, String)
          Charts.new.period_params(range, from, to)
        end

        def self.resolve_period(range : String, from : String?, to : String?, now : Int64 = Time.utc.to_unix) : {String, Int64?, Int64?, String?}
          Charts.new.resolve_period(range, from, to, now)
        end

        def self.chart_url(vm : Hotdish::VMs::VM, metric : String, range : String, from : Int64? = nil, to : Int64? = nil) : String
          Charts.new.chart_url(vm, metric, range, from, to)
        end

        def self.charts(vm : Hotdish::VMs::VM, range : String, from : Int64? = nil, to : Int64? = nil) : Array(ChartSpec)
          Charts.new.charts(vm, range, from, to)
        end

        def self.chart_capacity(metric : String, cpus : Int32?, cpu_unit : String, memory_bytes : Int64?) : Tuple(Float64?, String)
          Charts.new.chart_capacity(metric, cpus, cpu_unit, memory_bytes)
        end

        def self.overview_charts(vm : Hotdish::VMs::VM, range : String, from : Int64? = nil, to : Int64? = nil) : Array(ChartSpec)
          Charts.new.overview_charts(vm, range, from, to)
        end

        def self.details_summary(raw : String) : String
          Activity.new.details_summary(raw)
        end

        def self.history(vm_name : String, since : Int64) : Array(HistoryRow)
          Activity.new.history(vm_name, since)
        end

        def self.audit_label(action : String) : String
          Activity.new.audit_label(action)
        end

        def self.activity(history : Array(HistoryRow), jobs : Array(Hotdish::Jobs::Job)) : Array(ActivityRow)
          Activity.new.activity(history, jobs)
        end

        def self.load_backup_facts(page : VmPage, vm : Hotdish::VMs::VM) : Nil
          Protection.new.load_backup_facts(page, vm)
        end

        EVENTS_SHOWN = 5

        def self.load_overview_extras(page : VmPage, vm : Hotdish::VMs::VM, now : Time = Time.utc) : Nil
          Protection.new.load_overview_extras(page, vm, now)
        end

        def self.console_text(vm : Hotdish::VMs::VM) : String
          Activity.new.console_text(vm)
        end

        def self.run_summary(result : HostTypes::ExecResult) : String
          Activity.new.run_summary(result)
        end

        def self.load_snapshots(page : VmPage, vm : Hotdish::VMs::VM) : Nil
          Protection.new.load_snapshots(page, vm)
        end

        def self.load_features(page : VmPage, vm : Hotdish::VMs::VM) : Nil
          Configuration.new.load_features(page, vm)
        end

        def self.integration_status(row : Hotdish::GuestIntegrations::Row) : {String, String}
          Configuration.new.integration_status(row)
        end

        def self.integration_json(row : Hotdish::GuestIntegrations::Row) : NamedTuple
          VmJson.new.integration_json(row)
        end

        DATETIME_FORMAT = "%Y-%m-%dT%H:%M"

        def self.default_restart_at(now : Time = Time.local) : Int64
          RestartTime.new.default_restart_at(now)
        end

        def self.datetime_value(unix : Int64) : String
          RestartTime.new.datetime_value(unix)
        end

        def self.parse_datetime(text : String?) : Time
          RestartTime.new.parse_datetime(text)
        end

        def self.load_pending(page : VmPage, vm : Hotdish::VMs::VM) : Nil
          Configuration.new.load_pending(page, vm)
        end

        def self.load_config(page : VmPage, vm : Hotdish::VMs::VM) : Nil
          Configuration.new.load_config(page, vm)
        end

        def self.feature_rows(features : HostTypes::VmFeatures) : Array({String, String, Bool})
          Configuration.new.feature_rows(features)
        end

        def self.load_network(page : VmPage, vm : Hotdish::VMs::VM) : Nil
          Networking.new.load_network(page, vm)
        end

        def self.private_choices(host_id : Int64? = nil) : Array(PrivateChoice)
          Networking.new.private_choices(host_id)
        end

        def self.load_firewalls(page : VmPage, vm : Hotdish::VMs::VM) : Nil
          Networking.new.load_firewalls(page, vm)
        end

        def self.page(vm : Hotdish::VMs::VM, tab : String, range : String, month : String? = nil, from : String? = nil, to : String? = nil, section : String? = nil) : VmPage
          PageBuilder.new.page(vm, tab, range, month, from, to, section)
        end
      end
    end
  end
end
