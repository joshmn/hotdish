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

    class HostPage
      property row : Presenters::HostInventory::Row
      property tab : String
      property range : String
      property range_from : Int64? = nil
      property range_to : Int64? = nil
      property range_error : String? = nil
      property stats : HostTypes::HostStats? = nil
      property vms : Array(HostVm) = [] of HostVm
      property jobs : Array(Hotdish::Jobs::Job) = [] of Hotdish::Jobs::Job
      property job_paths : Hash({String, Int64}, String) = {} of {String, Int64} => String
      property job_places : Hash(Int64, Hotdish::Jobs::Slots::Place) = {} of Int64 => Hotdish::Jobs::Slots::Place
      property allocated_vcpus : Int32 = 0
      property allocated_ram_mb : Int64 = 0
      property charts : Array(ChartSpec) = [] of ChartSpec
      property bandwidth : BandwidthView? = nil
      property health : Array(HostVmHealth) = [] of HostVmHealth
      property smart : Array(HostTypes::SmartReport) = [] of HostTypes::SmartReport
      property disk_uses : Array(DiskUse) = [] of DiskUse
      property disk_totals : HostDiskTotals? = nil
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
      property fresh : Bool = false
      property checked_at : Int64? = nil
      property updates_checked_at : Int64? = nil
      property lockdown : Lockdown? = nil
      property pool : StoragePool? = nil
      property addresses : AddressSummary? = nil
      property hardware : HardwarePresenter::Report? = nil
      property iso_connected : Bool = false
      property isos : Hotdish::Isos::Listing? = nil
      property iso_users : Hash(Int64, Array(String)) = {} of Int64 => Array(String)
      property iso_folder : String = ""
      property iso_folder_set : String? = nil
      property iso_default_folder : String = ""

      def initialize(@row : Presenters::HostInventory::Row, @tab : String = "overview", @range : String = "1h")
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
      VMS_SHOWN = 10

      TABS = [
        {"overview", "Overview"}, {"charts", "Monitoring"}, {"maintenance", "Maintenance"}, {"hardware", "Hardware"}, {"ips", "Network"}, {"settings", "Settings"},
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

      def self.attention(row : Presenters::HostInventory::Row, outside : Int32 = 0, libvirtd_down : Bool = false) : Array(HostAttention)
        items = [] of HostAttention
        if libvirtd_down
          items << HostAttention.new("libvirtd isn't running", "Hot Dish can't start, stop or change VMs on #{row.name} until it's back. VMs already running keep running.", "link", "Open shell", "/hosts/#{row.id}/terminal")
        end
        if outside > 0
          items << HostAttention.new("#{outside} #{outside == 1 ? "VM on #{row.name} isn't" : "VMs on #{row.name} aren't"} in Hot Dish yet", "Hot Dish can see #{outside == 1 ? "it" : "them"} but doesn't manage #{outside == 1 ? "it" : "them"}.", "link", "Bring them in", "/hosts/#{row.id}/bring-in")
        end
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

      LOCKDOWN_KEYS  = ["ssh_key_only", "ssh_tailscale_only", "ssh_allowlist", "ssh_closed", "firewall"]
      LOCKDOWN_SHOWN = 5

      def self.cpu_name(model : String?) : String?
        text = model.try(&.strip) || return
        text = text.gsub(/\((R|TM|tm|r)\)/, "").gsub(/\s*@.*\z/, "").gsub(/\b\d+-Core\b/i, "")
        text = text.gsub(/\b(Processor|CPU)\b/, "").sub(/\A(AMD|Intel|Ampere)\s+/, "")
        text = text.squeeze(' ').strip
        text.empty? ? nil : text
      end

      def self.hardware_text(model : String?, threads : Int32?, memory_bytes : Int64?, sockets : Int32? = nil) : String?
        parts = [] of String
        if name = cpu_name(model)
          parts << (sockets && sockets > 1 ? "#{sockets} x #{name}" : name)
        elsif threads
          parts << "#{threads} CPU threads"
        end
        parts << "#{ram_text(memory_bytes)} RAM" if memory_bytes
        parts.empty? ? nil : parts.join(", ")
      end

      def self.ram_text(bytes : Int64) : String
        gib = bytes / (1024.0 * 1024 * 1024)
        return Hotdish::Web::Params.size_text(bytes // (1024 * 1024)) if gib < 10
        gib >= 1024 ? "#{(gib / 1024).round(1).to_s.chomp(".0")} TB" : "#{gib.round.to_i} GB"
      end

      def self.os_text(name : String?) : String?
        text = name.try(&.strip) || return
        text = text.sub("GNU/Linux ", "").gsub(/\s*\([^)]*\)/, "").sub(/\s+LTS\z/, "")
        text = text.sub(/(\d+\.\d+)\.\d+/, "\\1").strip
        text.empty? ? nil : text
      end

      def self.kernel_short(version : String?) : String?
        version.try { |text| text[/\A\d+\.\d+/]? }
      end

      def self.kernel_plain(version : String) : String
        version[/\A\d+\.\d+(\.\d+)?(-\d+)?/]? || version
      end

      def self.version_key(version : String) : Array(Int32)
        version.scan(/\d+/).map { |match| match[0].to_i? || 0 }
      end

      def self.system_text(os_name : String?, kernel : String?, arch : String?) : String
        os = os_text(os_name)
        short = kernel_short(kernel)
        return "#{os}, kernel #{short}" if os && short
        os || (short ? "Kernel #{short}" : nil) || arch || "-"
      end

      def self.kernel_waiting(installed : String?, running : String?) : String?
        return unless installed && running
        return if installed == running
        newer = version_key(installed) <=> version_key(running)
        return unless newer > 0
        "#{kernel_plain(installed)} installed, running #{kernel_plain(running)}"
      end

      def self.lockdown(checks : Array(HostTypes::HardeningCheck)?, choices : Hotdish::HostHardening::Choices?, reboot : Bool, kernel : String? = nil) : Lockdown
        items = checks.try { |found| Hotdish::HostHardening::Checklist.build(found, choices).items } || [] of Hotdish::HostHardening::Checklist::Item
        rows = [] of LockdownRow
        items.each do |item|
          next unless item.group.harden? || item.group.you?
          rows << LockdownRow.new(Hotdish::HostHardening::Checklist::OFF_TITLES[item.key]? || item.title, nil, false)
        end
        if kernel
          rows << LockdownRow.new("Kernel update waiting on a reboot", kernel, false)
        elsif reboot
          rows << LockdownRow.new("Updates are waiting on a reboot", "They take effect once the host restarts.", false)
        end
        fine = items.select(&.group.fine?)
        picked = fine.select { |item| LOCKDOWN_KEYS.includes?(item.key) }.sort_by { |item| LOCKDOWN_KEYS.index(item.key) || 0 }
        picked += fine.reject { |item| LOCKDOWN_KEYS.includes?(item.key) }
        room = {LOCKDOWN_SHOWN - rows.size, 0}.max
        shown = picked.first(room)
        Lockdown.new(shown.map { |item| LockdownRow.new(item.title, nil, true) } + rows, fine.size - shown.size, !items.empty?, reboot || !kernel.nil?, fine.size, items.size, kernel)
      end

      def self.storage_pool(host_id : Int64) : StoragePool?
        latest = Hotdish::Monitoring.store.capacity(host_id) || return
        cap = latest.capacity
        return if cap.disk_total_bytes <= 0
        StoragePool.new(cap.storage_path, cap.disk_total_bytes, {cap.disk_total_bytes - cap.disk_free_bytes, 0_i64}.max, cap.disk_allocated_virtual_bytes)
      end

      def self.address_summary(host_id : Int64) : AddressSummary?
        subnets = Hotdish::VMs::IpPool.subnets(host_id)
        return if subnets.empty?
        total = Hotdish.db.reader.scalar("SELECT COUNT(*) FROM ips i JOIN subnets s ON s.id = i.subnet_id WHERE s.host_id = ? AND s.family = 4", host_id).as(Int64).to_i32
        free = Hotdish::VMs::IpPool.free_count(host_id)
        v4, v6 = subnets.partition { |subnet| !subnet.ipv6? }
        AddressSummary.new(total - free, total, v4.map(&.cidr), v6.map(&.cidr))
      end

      def self.ranges_text(summary : AddressSummary) : String
        text = summary.ranges.size > 1 ? "#{summary.ranges[0..-2].join(", ")} and #{summary.ranges.last}" : summary.ranges.join
        return text if summary.ipv6.empty?
        six = summary.ipv6.join(", ")
        text.empty? ? six : "#{text}, plus #{six}"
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

      def self.page(row : Presenters::HostInventory::Row, tab : String, range : String, month : String? = nil, from : String? = nil, to : String? = nil, fresh : Bool = false) : HostPage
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
        page.updates = Hotdish::HostCache.updates(row.id).try(&.[0])
        case tab
        when "overview"
          extra = Hotdish::VMs::Disks.totals
          page.vms = machines.sort_by(&.name).map do |machine|
            stats = Hotdish::Monitoring.latest_vm(machine.name)
            written = Hotdish::Monitoring.store.host_disk(row.id, machine.name).try(&.bytes)
            HostVm.new(machine, VMPresenter.state(machine, stats), stats, written, (machine.disk_gb + (extra[machine.id]? || 0_i64)) * DiskUsePresenter::GB)
          end
          page.lockdown = lockdown(Hotdish::HostHardening.cached(row.id), Hotdish::HostHardening::Policy.effective(row.id), page.reboot_required?, kernel_waiting(row.kernel_installed, row.kernel_running))
          page.pool = storage_pool(row.id)
          page.addresses = address_summary(row.id)
          page.health = health(row.id)
        when "hardware"
          page.hardware = HardwarePresenter.load(row.id)
        when "isos"
          load_isos(page)
        when "charts"
          page.charts = charts(row.id, range, range_from, range_to, page.stats)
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
          page.job_places = Hotdish::Jobs::Slots.places(page.jobs.select(&.waiting?).map(&.id))
        when "ips"
          page.blocks = Hotdish::VMs::IpPool.subnets(row.id).map { |subnet| SubnetBlock.new(subnet, Hotdish::VMs::IpPool.addresses(subnet.id)) }
          page.vm_names = machines.to_h { |machine| {machine.id, machine.name} }
        end
        page
      end

      def self.load_isos(page : HostPage) : Nil
        id = page.row.id
        page.iso_folder_set = Hotdish::Isos.host_folder(id)
        page.iso_default_folder = Hotdish::Isos.default_folder
        page.iso_folder = page.iso_folder_set || page.iso_default_folder
        host = Hotdish::Hosts.get?(id)
        page.iso_connected = !host.nil?
        return unless host
        listing = Hotdish::Isos.listing(host)
        page.isos = listing
        page.iso_folder = listing.folder
        page.iso_users = Hotdish::Isos::Repo.users_for(listing.isos.map(&.id))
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

      def self.charts(host_id : Int64, range : String, from : Int64? = nil, to : Int64? = nil, stats : HostTypes::HostStats? = nil) : Array(ChartSpec)
        specs = CHARTS.map do |(title, unit, lines)|
          entries = lines.map { |(label, metric)| series_entry(host_id, metric, label, range, from, to) }
          capacity, capacity_unit = VMPresenter.chart_capacity(lines.first[1], stats.try(&.cpu_count), "threads", stats.try { |current| current.memory_total_kb * 1024 })
          ChartSpec.new(title, unit, entries.to_json, capacity: capacity, capacity_unit: capacity_unit)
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

      def self.health_note(health : HostVmHealth?) : String?
        return unless health && health.state == "running"
        problems = [] of String
        problems << "guest agent not answering" if health.agent == "offline"
        problems << "off Tailscale" if health.tailscale == "offline"
        return if problems.empty?
        text = problems.join(", ")
        text[0].upcase + text[1..]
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
