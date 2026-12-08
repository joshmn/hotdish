require "json"
require "./vm_presenter"
require "./bandwidth_presenter"
require "../../hosts"
require "../../vms/ip_pool"
require "../../host_hardening"
require "../../host_cache"
require "./job_subjects"
require "./host_usage"

module Hotdish
  module Web
    record HostVm, vm : Hotdish::VMs::VM, state : String, stats : HostTypes::DomainStats?
    record HostVmHealth, name : String, desired : String, state : String, agent : String, tailscale : String

    class HostPage
      property row : Routes::Hosts::Row
      property tab : String
      property range : String
      property range_from : Int64? = nil
      property range_to : Int64? = nil
      property range_error : String? = nil
      property stats : HostTypes::HostStats? = nil
      property vms : Array(HostVm) = [] of HostVm
      property jobs : Array(Hotdish::Jobs::Job) = [] of Hotdish::Jobs::Job
      property job_paths : Hash({String, Int64}, String) = {} of {String, Int64} => String
      property allocated_vcpus : Int32 = 0
      property allocated_ram_mb : Int64 = 0
      property charts : Array(ChartSpec) = [] of ChartSpec
      property bandwidth : BandwidthView? = nil
      property health : Array(HostVmHealth) = [] of HostVmHealth
      property smart : Array(HostTypes::SmartReport) = [] of HostTypes::SmartReport
      property disk_uses : Array(DiskUse) = [] of DiskUse
      property disk_totals : HostDiskTotals? = nil
      property usage : HostUsage? = nil
      property smart_error : String? = nil
      property hardening : Array(HostTypes::HardeningCheck) = [] of HostTypes::HardeningCheck
      property hardening_error : String? = nil
      property hardening_summary : Hotdish::HostHardening::Checklist::Summary? = nil
      property hardening_checked_at : Int64? = nil
      property harden_error : String? = nil
      property harden_job : Int64? = nil
      property tailscale_ssh : String? = nil
      property tailscale_ssh_error : String? = nil
      property vm_firewalls : String? = nil
      property vm_firewalls_error : String? = nil
      property choices : Hotdish::HostHardening::Choices = Hotdish::HostHardening::Choices.new
      property overrides : Hash(String, String) = {} of String => String
      property panel_values : Hash(String, String) = {} of String => String
      property choices_supported : Bool = false
      property hardened : Bool = false
      property choices_changed : Bool = false
      property updates : HostTypes::PendingUpdates? = nil
      property updates_error : String? = nil
      property restarting : Array(String) = [] of String
      property upgrading : Bool = false
      property blocks : Array(SubnetBlock) = [] of SubnetBlock
      property vm_names : Hash(Int64, String) = {} of Int64 => String
      property error : String? = nil
      property form : HostIpForm = HostIpForm.defaults
      property fresh : Bool = false
      property checked_at : Int64? = nil
      property updates_checked_at : Int64? = nil

      def initialize(@row : Routes::Hosts::Row, @tab : String = "overview", @range : String = "1h")
      end

      def reboot_required? : Bool
        updates.try(&.reboot_required) || false
      end

      def live_tab? : Bool
        HostPresenter::LIVE_TABS.includes?(tab)
      end

      def checked_for(key : String) : Int64?
        key == "updates" ? updates_checked_at : checked_at
      end

      def group : String
        HostPresenter.group(tab)
      end

      def checking? : Bool
        live_tab? && !fresh
      end
    end

    record HostIpForm, addresses : String, gateway : String, dns : String, provider_macs : Bool, macs : String, vlan : String = "" do
      def self.defaults : HostIpForm
        new("", "", Hotdish::Settings.get("vm.dns", "").split(',').map(&.strip).reject(&.empty?).join(", "), false, "")
      end

      def self.from_fields(fields : Params::Fields) : HostIpForm
        new(
          Params.text(fields, "addresses") || "",
          Params.text(fields, "gateway") || "",
          Params.words(fields, "dns").join(", "),
          Params.bool(Params.text(fields, "provider_macs"), false),
          lines(fields["macs"]?).join("\n"),
          Params.text(fields, "vlan") || ""
        )
      end

      def self.lines(value : String | Array(String) | Nil) : Array(String)
        items = case value
                when Array(String) then value
                when String        then value.lines
                else                    [] of String
                end
        items.map(&.strip).reject(&.empty?)
      end
    end

    record ChipTemps, name : String, sensors : Array({String, Float64}), hottest : Float64

    record HostAttention, title : String, detail : String, action : String, label : String, path : String

    module HostPresenter
      TABS = [
        {"overview", "Overview"}, {"charts", "Monitoring"}, {"maintenance", "Maintenance"}, {"ips", "Network"}, {"settings", "Settings"},
      ]
      SETTINGS_SECTIONS    = [{"settings", "General"}, {"storage", "Storage"}, {"isos", "ISOs"}]
      MAINTENANCE_SECTIONS = [{"security", "Security"}, {"updates", "Updates"}, {"agent", "Agent"}, {"jobs", "Jobs"}]
      ALIASES              = {"maintenance" => "security"}
      LIVE_TABS            = ["storage", "security", "updates"]
      MOVED                = {"hardware" => {"overview", "hardware"}, "bandwidth" => {"charts", "bandwidth"}}
      CHARTS               = [
        {"CPU usage", "percent", [{"CPU", "cpu"}]},
        {"Memory usage", "percent", [{"Memory", "mem"}]},
        {"Network", "bytes_per_second", [{"In", "net_rx"}, {"Out", "net_tx"}]},
        {"Disk", "bytes_per_second", [{"Read", "disk_read"}, {"Write", "disk_write"}]},
        {"Load, 1 minute", "number", [{"Load", "load1"}]},
      ]

      def self.path(id : Int64, tab : String = "overview") : String
        tab = ALIASES.fetch(tab, tab)
        tab == "overview" ? "/hosts/#{id}" : "/hosts/#{id}/#{tab}"
      end

      def self.redirect_for(id : Int64, tab : String?, query : URI::Params) : String?
        if tab.nil?
          legacy = query["tab"]? || return nil
          return canonical_path(id, legacy, query) || path(id)
        end
        return nil unless tab == "overview" || ALIASES.has_key?(tab) || MOVED.has_key?(tab)
        canonical_path(id, tab, query) || path(id)
      end

      def self.canonical_path(id : Int64, tab : String, query : URI::Params) : String?
        rest = URI::Params.new
        query.each { |key, value| rest.add(key, value) unless key == "tab" || (key == "month" && MOVED.has_key?(tab)) }
        if moved = moved_path(id, tab, query["month"]?)
          base, hash, anchor = moved.partition('#')
          return rest.empty? ? moved : "#{base}#{base.includes?('?') ? '&' : '?'}#{rest}#{hash}#{anchor}"
        end
        return nil unless page_keys.includes?(tab)
        base = path(id, tab)
        rest.empty? ? base : "#{base}?#{rest}"
      end

      def self.tab_keys : Array(String)
        TABS.map(&.[0])
      end

      def self.page_keys : Array(String)
        tab_keys + SETTINGS_SECTIONS.map(&.[0]) + MAINTENANCE_SECTIONS.map(&.[0]) + ALIASES.keys
      end

      def self.group(tab : String) : String
        return "settings" if SETTINGS_SECTIONS.any? { |(key, _)| key == tab }
        return "maintenance" if MAINTENANCE_SECTIONS.any? { |(key, _)| key == tab } || tab == "maintenance"
        tab
      end

      def self.settings_items(id : Int64) : Array({String, String, String})
        SETTINGS_SECTIONS.map { |(key, label)| {key, label, path(id, key)} }
      end

      def self.maintenance_items(id : Int64) : Array({String, String, String})
        MAINTENANCE_SECTIONS.map { |(key, label)| {key, label, path(id, key)} }
      end

      def self.temperature_chips(sensors : Array(HostTypes::Temperature)) : Array(ChipTemps)
        sensors.group_by { |sensor| sensor.chip.presence || sensor.label.partition(' ')[0] }.map do |chip, group|
          rows = group.map { |sensor| {sensor.label.starts_with?("#{chip} ") ? sensor.label.lchop("#{chip} ") : sensor.label, sensor.celsius} }
          ChipTemps.new(chip, rows, group.max_of(&.celsius))
        end
      end

      def self.attention(row : Routes::Hosts::Row) : Array(HostAttention)
        items = [] of HostAttention
        if row.needs_hardening
          items << HostAttention.new("Not hardened", "Harden locks down SSH and adds a firewall. Have another way in first, like IPMI or a rescue console, in case it locks you out.", "link", "Harden", path(row.id, "security"))
        end
        if row.too_old?
          items << HostAttention.new("Agent #{row.agent_version || "unknown"} is too old to connect", "Upgrading restarts the agent, not your VMs.", row.connected ? "upgrade" : "none", "Upgrade agent", "/hosts/#{row.id}/upgrade")
        elsif row.behind_panel?
          detail = row.choices_blocked ? "Upgrading restarts the agent, not your VMs. Your hardening choices apply once the agent is current." : "Upgrading restarts the agent, not your VMs."
          items << HostAttention.new("Agent #{row.agent_version || "unknown"} is older than the panel", detail, row.connected ? "upgrade" : "none", "Upgrade agent", "/hosts/#{row.id}/upgrade")
        end
        items
      end

      def self.fresh_path(id : Int64, tab : String) : String
        "/hosts/#{id}/#{tab}/fresh"
      end

      def self.moved_path(id : Int64, tab : String, month : String? = nil) : String?
        target = MOVED[tab]? || return nil
        base = path(id, target[0])
        base += "#{base.includes?('?') ? '&' : '?'}month=#{URI.encode_www_form(month)}" if month && target[0] == "charts"
        "#{base}##{target[1]}"
      end

      def self.page(row : Routes::Hosts::Row, tab : String, range : String, month : String? = nil, from : String? = nil, to : String? = nil, fresh : Bool = false) : HostPage
        tab = "overview" unless page_keys.includes?(tab)
        tab = ALIASES.fetch(tab, tab) unless fresh && LIVE_TABS.includes?(tab)
        range, range_from, range_to, range_error = VMPresenter.resolve_period(range, from, to)
        page = HostPage.new(row, tab, range)
        page.fresh = fresh
        page.range_from = range_from
        page.range_to = range_to
        page.range_error = range_error
        page.stats = Hotdish::Monitoring.latest_host(row.id)
        machines = Hotdish::VMs::Repo.for_host(row.id)
        page.allocated_vcpus = machines.sum(&.vcpus)
        page.allocated_ram_mb = machines.sum(&.ram_mb.to_i64)
        live = fresh ? Hotdish::Hosts.get?(row.id) : nil
        case tab
        when "overview"
          page.vms = machines.sort_by(&.name).map do |machine|
            stats = Hotdish::Monitoring.latest_vm(machine.name)
            HostVm.new(machine, VMPresenter.state(machine, stats), stats)
          end
          page.health = health(row.id)
          page.usage = HostUsagePresenter.build(page.vms, page.stats, vm_disk_totals(machines, page.stats))
        when "charts"
          page.charts = charts(row.id, range, range_from, range_to)
          page.bandwidth = BandwidthPresenter.view(row.id, nil, month)
        when "storage"
          load_smart(page, live)
          load_disk_uses(page, machines)
        when "security"
          load_hardening(page, live)
          load_tailscale_ssh(page, live)
          load_vm_firewalls(page, live)
          page.checked_at = page.hardening_checked_at
        when "updates"
          load_updates(page, live, machines)
        when "jobs"
          page.jobs = Hotdish::Jobs.for_subject(Hotdish::Jobs::Subject::HOST, row.id, 50)
          page.job_paths = JobSubjects.paths_for(page.jobs)
        when "ips"
          page.blocks = Hotdish::VMs::IpPool.subnets(row.id).map { |subnet| SubnetBlock.new(subnet, Hotdish::VMs::IpPool.addresses(subnet.id)) }
          page.vm_names = machines.to_h { |machine| {machine.id, machine.name} }
        end
        page
      end

      def self.vm_disk_totals(machines : Array(Hotdish::VMs::VM), stats : HostTypes::HostStats?) : HostDiskTotals
        extra = Hotdish::VMs::Disks.totals
        uses = machines.map { |machine| DiskUsePresenter.for(machine, machine.disk_gb + (extra[machine.id]? || 0_i64), false, limit: 100.0) }
        DiskUsePresenter.totals(uses, stats)
      end

      def self.load_disk_uses(page : HostPage, machines : Array(Hotdish::VMs::VM)) : Nil
        extra = Hotdish::VMs::Disks.totals
        limit = DiskUsePresenter.limit
        page.disk_uses = machines.sort_by(&.name).map do |machine|
          running = VMPresenter.state(machine, Hotdish::Monitoring.latest_vm(machine.name)) == "running"
          DiskUsePresenter.for(machine, machine.disk_gb + (extra[machine.id]? || 0_i64), running, limit: limit)
        end
        page.disk_totals = DiskUsePresenter.totals(page.disk_uses, page.stats)
      end

      def self.load_smart(page : HostPage, live : Hotdish::Host?) : Nil
        id = page.row.id
        if cached = Hotdish::HostCache.smart(id)
          page.smart, page.checked_at = cached
        end
        return unless page.fresh
        begin
          raise Hotdish::Host::AgentUnavailable.new("this host isn't connected, so the drives can't be read") unless live
          page.smart = Hotdish::HostCache.refresh_smart(id, live)
          page.checked_at = Time.utc.to_unix
        rescue error : Hotdish::Host::Error
          page.smart_error = VMPresenter.sentence(error.message || "Couldn't read the drives.")
        end
      end

      def self.load_hardening(page : HostPage, live : Hotdish::Host?) : Nil
        id = page.row.id
        page.harden_error = Hotdish::HostHardening.last_error(id)
        page.harden_job = Hotdish::HostHardening.running_job(id)
        page.hardening = Hotdish::HostHardening.cached(id) || [] of HostTypes::HardeningCheck
        page.hardening_checked_at = Hotdish.db.reader.query_one?("SELECT hardening_checked_at FROM hosts WHERE id = ?", id, as: Int64?) unless page.hardening.empty?
        if page.fresh
          begin
            raise Hotdish::Host::AgentUnavailable.new("this host isn't connected, so the checks can't run") unless live
            page.hardening = Hotdish::HostHardening.refresh(id, live)
            page.hardening_checked_at = Time.utc.to_unix
          rescue error : Hotdish::Host::Error
            page.hardening_error = VMPresenter.sentence(error.message || "Couldn't run the checks.")
          end
        end
        page.choices = Hotdish::HostHardening::Policy.effective(id)
        page.overrides = Hotdish::HostHardening::Policy.overrides(id)
        page.panel_values = Hotdish::HostHardening::Policy.defaults
        page.choices_supported = Hotdish::HostHardening.choices_supported?(id)
        page.hardened = Hotdish::HostHardening.hardened?(id)
        page.choices_changed = Hotdish::HostHardening.choices_changed?(id)
        page.hardening_summary = Hotdish::HostHardening::Checklist.build(page.hardening, page.choices) unless page.hardening.empty?
      end

      def self.load_tailscale_ssh(page : HostPage, live : Hotdish::Host?) : Nil
        id = page.row.id
        page.tailscale_ssh = Hotdish::HostCache.tailscale_ssh(id)
        return unless page.fresh
        return page.tailscale_ssh_error = "This host isn't connected right now." unless live
        page.tailscale_ssh = Hotdish::HostCache.refresh_tailscale_ssh(id, live)
      rescue error : Hotdish::Host::Error
        page.tailscale_ssh_error = VMPresenter.sentence(error.message || "Couldn't read the Tailscale SSH state.")
      end

      def self.load_vm_firewalls(page : HostPage, live : Hotdish::Host?) : Nil
        return unless page.fresh
        return page.vm_firewalls_error = "This host isn't connected right now." unless live
        page.vm_firewalls = live.vm_firewalls
      rescue error : Hotdish::Host::Error
        page.vm_firewalls_error = VMPresenter.sentence(error.message || "Couldn't read whether VM firewalls are on.")
      end

      def self.load_updates(page : HostPage, live : Hotdish::Host?, machines : Array(Hotdish::VMs::VM)) : Nil
        id = page.row.id
        page.restarting = machines.select { |machine| machine.desired_state == "running" && machine.status == "ready" }.map(&.name).sort!
        page.upgrading = Hotdish.db.reader.query_one("SELECT COUNT(*) FROM jobs WHERE host_id = ? AND kind = 'host.upgrade' AND status IN ('queued', 'running')", id, as: Int64) > 0
        if cached = Hotdish::HostCache.updates(id)
          page.updates, page.updates_checked_at = cached
        end
        return unless page.fresh
        begin
          raise Hotdish::Host::AgentUnavailable.new("this host isn't connected, so the updates can't be read") unless live
          page.updates = Hotdish::HostCache.refresh_updates(id, live)
          page.updates_checked_at = Time.utc.to_unix
        rescue error : Hotdish::Host::Error
          page.updates_error = VMPresenter.sentence(error.message || "Couldn't read the updates.")
        end
      end

      def self.charts(host_id : Int64, range : String, from : Int64? = nil, to : Int64? = nil) : Array(ChartSpec)
        specs = CHARTS.map do |(title, unit, lines)|
          entries = lines.map { |(label, metric)| series_entry(host_id, metric, label, range, from, to) }
          ChartSpec.new(title, unit, entries.to_json)
        end
        specs.concat(temperature_charts(host_id, range, from, to))
        specs
      end

      def self.temperature_charts(host_id : Int64, range : String, from : Int64?, to : Int64?) : Array(ChartSpec)
        metrics = Hotdish::Monitoring.temperature_metrics(host_id)
        hottest = metrics.select(&.starts_with?("temphot:"))
        sensors = metrics.select(&.starts_with?("temp:"))
        specs = [] of ChartSpec
        return specs if hottest.empty? && sensors.empty?
        headline = hottest.empty? ? sensors : hottest
        entries = headline.map { |metric| series_entry(host_id, metric, metric.partition(":")[2], range, from, to) }
        specs << ChartSpec.new(hottest.empty? ? "Temperature" : "Temperature, hottest sensor on each chip", "celsius", entries.to_json)
        return specs if hottest.empty?
        chips = hottest.map(&.partition(":")[2]).sort_by { |chip| -chip.size }
        sensors.group_by { |metric| chips.find { |chip| metric.partition(":")[2].starts_with?("#{chip} ") } || metric.partition(":")[2].partition(" ")[0] }.to_a.sort_by(&.[0]).each do |chip, group|
          next if group.size < 2
          lines = group.map { |metric| series_entry(host_id, metric, metric.partition(":")[2].lchop("#{chip} "), range, from, to) }
          specs << ChartSpec.new("#{chip}, every sensor", "celsius", lines.to_json, true)
        end
        specs
      end

      def self.series_entry(host_id : Int64, metric : String, label : String, range : String, from : Int64?, to : Int64?) : NamedTuple(url: String, label: String, metric: String)
        query = HTTP::Params.encode({"host_id" => host_id.to_s, "subject" => "host", "metric" => metric}.merge(VMPresenter.period_params(range, from, to)))
        {url: "/api/v1/metrics?#{query}", label: label, metric: metric}
      end

      def self.health(host_id : Int64) : Array(HostVmHealth)
        store = Hotdish::Monitoring.store
        Hotdish::VMs::Repo.for_host(host_id).sort_by(&.name).map do |machine|
          state = store.vm_state(host_id, machine.name)
          agent = store.agent_state(host_id, machine.name)
          tailscale = store.tailscale(machine.name)
          HostVmHealth.new(
            machine.name,
            machine.desired_state,
            state ? (state.up ? "running" : "offline") : "unknown",
            agent ? (agent.responsive ? "online" : "offline") : "unknown",
            tailscale.nil? ? "unknown" : (tailscale ? "online" : "offline")
          )
        end
      end

      def self.provider_macs(fields : Params::Fields) : Hash(String, String)
        macs = {} of String => String
        HostIpForm.lines(fields["macs"]?).each do |line|
          parts = line.split(/[\s,=]+/).reject(&.empty?)
          unless parts.size == 2
            raise Hotdish::VMs::ValidationError.new("#{line.inspect} needs an IP address and a MAC address, like 203.0.113.10 52:54:00:12:34:56")
          end
          macs[parts[0]] = parts[1]
        end
        macs
      end
    end
  end
end
