require "./host_presenter/paths"
require "./host_presenter/system_text"
require "./host_presenter/health"
require "./host_presenter/capacity"
require "./host_presenter/page_builder"
require "./host_presenter/storage"
require "./host_presenter/maintenance"
require "./host_presenter/charts"

require "./host_page"
require "../../hosts/host_updates"
require "json"
require "./vm_presenter"
require "./bandwidth_presenter"
require "../../hosts"
require "../../vms/ip_pool"
require "../../host_hardening"
require "../../host_cache"
require "./job_subjects"
require "./hardware_presenter"

module Hotdish
  module Web
    module Presenters
      record HostVm, vm : Hotdish::VMs::VM, state : String, stats : HostTypes::DomainStats?, disk_used : Int64? = nil, disk_total : Int64 = 0_i64
      record LockdownRow, title : String, detail : String?, ok : Bool
      record Lockdown, rows : Array(LockdownRow), passing : Int32, checked : Bool, reboot : Bool, passed : Int32 = 0, total : Int32 = 0, kernel : String? = nil
      record StoragePool, path : String, total : Int64, used : Int64, promised : Int64 do
        def used_percent : Float64
          total > 0 ? (used * 100.0 / total).clamp(0.0, 100.0).round(1) : 0.0
        end

        def promised_percent : Float64
          total > 0 ? (promised * 100.0 / total).clamp(0.0, 100.0).round(1) : 0.0
        end
      end
      record AddressSummary, used : Int32, total : Int32, ranges : Array(String), ipv6 : Array(String)
      record HostVmHealth, name : String, desired : String, state : String, agent : String, tailscale : String

      record ChipTemps, name : String, sensors : Array({String, Float64}), hottest : Float64

      record HostAttention, title : String, detail : String, action : String, label : String, path : String

      module HostPresenter
        VMS_SHOWN = 10

        TABS = [
          {"overview", "Overview"}, {"health", "Health"}, {"charts", "Monitoring"}, {"maintenance", "Maintenance"}, {"hardware", "Hardware"}, {"ips", "Network"}, {"settings", "Settings"},
        ]
        SETTINGS_SECTIONS    = [{"settings", "General"}, {"storage", "Storage"}, {"isos", "ISOs"}]
        MAINTENANCE_SECTIONS = [{"security", "Security"}, {"updates", "Updates"}, {"agent", "Agent"}, {"jobs", "Jobs"}]
        ALIASES              = {"maintenance" => "security"}
        LIVE_TABS            = ["storage", "security", "updates"]
        MOVED                = {"bandwidth" => {"charts", "bandwidth"}}
        CHARTS               = [
          {"CPU usage", "percent", [{"CPU", "cpu"}]},
          {"Memory usage", "percent", [{"Memory", "mem"}]},
          {"Network", "bytes_per_second", [{"In", "net_rx"}, {"Out", "net_tx"}]},
          {"Disk", "bytes_per_second", [{"Read", "disk_read"}, {"Write", "disk_write"}]},
          {"Load, 1 minute", "number", [{"Load", "load1"}]},
        ]

        def self.path(id : Int64, tab : String = "overview") : String
          Paths.new.path(id, tab)
        end

        def self.redirect_for(id : Int64, tab : String?, query : URI::Params) : String?
          Paths.new.redirect_for(id, tab, query)
        end

        def self.canonical_path(id : Int64, tab : String, query : URI::Params) : String?
          Paths.new.canonical_path(id, tab, query)
        end

        def self.tab_keys : Array(String)
          Paths.new.tab_keys
        end

        def self.page_keys : Array(String)
          Paths.new.page_keys
        end

        def self.group(tab : String) : String
          Paths.new.group(tab)
        end

        def self.settings_items(id : Int64) : Array({String, String, String})
          Paths.new.settings_items(id)
        end

        def self.maintenance_items(id : Int64) : Array({String, String, String})
          Paths.new.maintenance_items(id)
        end

        def self.temperature_chips(sensors : Array(HostTypes::Temperature)) : Array(ChipTemps)
          Charts.new.temperature_chips(sensors)
        end

        def self.attention(row : Presenters::HostInventory::Row, outside : Int32 = 0, libvirtd_down : Bool = false) : Array(HostAttention)
          Health.new.attention(row, outside, libvirtd_down)
        end

        LOCKDOWN_KEYS  = ["ssh_key_only", "ssh_tailscale_only", "ssh_allowlist", "ssh_closed", "firewall"]
        LOCKDOWN_SHOWN = 5

        def self.cpu_name(model : String?) : String?
          SystemText.new.cpu_name(model)
        end

        def self.hardware_text(model : String?, threads : Int32?, memory_bytes : Int64?, sockets : Int32? = nil) : String?
          SystemText.new.hardware_text(model, threads, memory_bytes, sockets)
        end

        def self.ram_text(bytes : Int64) : String
          SystemText.new.ram_text(bytes)
        end

        def self.os_text(name : String?) : String?
          SystemText.new.os_text(name)
        end

        def self.kernel_short(version : String?) : String?
          SystemText.new.kernel_short(version)
        end

        def self.kernel_plain(version : String) : String
          SystemText.new.kernel_plain(version)
        end

        def self.version_key(version : String) : Array(Int32)
          SystemText.new.version_key(version)
        end

        def self.system_text(os_name : String?, kernel : String?, arch : String?) : String
          SystemText.new.system_text(os_name, kernel, arch)
        end

        def self.kernel_waiting(installed : String?, running : String?) : String?
          SystemText.new.kernel_waiting(installed, running)
        end

        def self.lockdown(checks : Array(HostTypes::HardeningCheck)?, choices : Hotdish::HostHardening::Choices?, reboot : Bool, kernel : String? = nil) : Lockdown
          Health.new.lockdown(checks, choices, reboot, kernel)
        end

        def self.storage_pool(host_id : Int64) : StoragePool?
          Capacity.new.storage_pool(host_id)
        end

        def self.address_summary(host_id : Int64) : AddressSummary?
          Capacity.new.address_summary(host_id)
        end

        def self.ranges_text(summary : AddressSummary) : String
          Capacity.new.ranges_text(summary)
        end

        def self.fresh_path(id : Int64, tab : String) : String
          Paths.new.fresh_path(id, tab)
        end

        def self.moved_path(id : Int64, tab : String, month : String? = nil) : String?
          Paths.new.moved_path(id, tab, month)
        end

        def self.page(row : Presenters::HostInventory::Row, tab : String, range : String, month : String? = nil, from : String? = nil, to : String? = nil, fresh : Bool = false) : HostPage
          PageBuilder.new.page(row, tab, range, month, from, to, fresh)
        end

        def self.load_isos(page : HostPage) : Nil
          Storage.new.load_isos(page)
        end

        def self.load_disk_uses(page : HostPage, machines : Array(Hotdish::VMs::VM)) : Nil
          Storage.new.load_disk_uses(page, machines)
        end

        def self.load_smart(page : HostPage, live : Hotdish::Host?) : Nil
          Storage.new.load_smart(page, live)
        end

        def self.load_hardening(page : HostPage, live : Hotdish::Host?) : Nil
          Maintenance.new.load_hardening(page, live)
        end

        def self.load_tailscale_ssh(page : HostPage, live : Hotdish::Host?) : Nil
          Maintenance.new.load_tailscale_ssh(page, live)
        end

        def self.load_vm_firewalls(page : HostPage, live : Hotdish::Host?) : Nil
          Maintenance.new.load_vm_firewalls(page, live)
        end

        def self.load_updates(page : HostPage, live : Hotdish::Host?, machines : Array(Hotdish::VMs::VM)) : Nil
          Maintenance.new.load_updates(page, live, machines)
        end

        def self.charts(host_id : Int64, range : String, from : Int64? = nil, to : Int64? = nil, stats : HostTypes::HostStats? = nil) : Array(ChartSpec)
          Charts.new.charts(host_id, range, from, to, stats)
        end

        def self.temperature_charts(host_id : Int64, range : String, from : Int64?, to : Int64?) : Array(ChartSpec)
          Charts.new.temperature_charts(host_id, range, from, to)
        end

        def self.series_entry(host_id : Int64, metric : String, label : String, range : String, from : Int64?, to : Int64?) : NamedTuple(url: String, label: String, metric: String)
          Charts.new.series_entry(host_id, metric, label, range, from, to)
        end

        def self.health_note(health : HostVmHealth?) : String?
          Health.new.health_note(health)
        end

        def self.health(host_id : Int64) : Array(HostVmHealth)
          Health.new.health(host_id)
        end
      end
    end
  end
end
