module Hotdish
  module Web
    module Presenters
      class HostDetails
        record Choice, key : String, label : String, current : String, panel : String, options : Array({String, String})
        record Disk, use : DiskUse, fullest : HostTypes::GuestFilesystem?, over : Bool
        record Machine, item : HostVm, note : String?
        record Addresses, block : SubnetBlock, free : Int32, available : Int32, used : Int32

        getter iso_error : String?
        getter connected : Bool
        getter can_run : Bool
        getter can_harden : Bool
        getter choices_summary : String
        getter ssh_access_note : Bool
        getter disks : Array(Disk)
        getter disk_shortfall : Int64?
        getter now : Int64
        getter hardware_text : String?
        getter hardware_upgrade : Bool
        getter system_text : String
        getter uptime_since : Int64?
        getter address : String
        getter reboot_due : Bool
        getter panel_version : String
        getter certificate_date : String?
        getter certificate_remaining : String?
        getter cpu_default : String
        getter receive : Int64?
        getter send : Int64?
        getter attention : Array(HostAttention)
        getter machines : Array(Machine)
        getter remaining_machines : Int32
        getter headline_charts : Array(ChartSpec)
        getter temperature_charts : Array(ChartSpec)
        getter detail_charts : Array(ChartSpec)
        getter temperatures : Array(ChipTemps)
        getter ipv4_blocks : Array(Addresses)
        getter ipv6_blocks : Array(Addresses)
        getter choices : Array(Choice)
        getter hardware_fields : Array({String, String?})
        getter disk_types : Hash(String, String)
        getter nic_speeds : Hash(String, String)
        getter gpu_names : Hash(String, String)
        getter bandwidth_day_prefix : String

        def initialize(page : HostPage, @now : Int64 = Time.utc.to_unix)
          @iso_error = page.iso_connected ? page.isos.try(&.error).try { |error| VMPresenter.sentence(error) } : nil
          row = page.row
          stats = page.stats
          @connected = !Hotdish::Hosts.get?(row.id).nil?
          @can_run = @connected && page.harden_job.nil?
          @can_harden = @can_run && (page.hardening_summary.try { |summary| summary.current && (!summary.fixes.empty? || page.choices_changed) } || false)
          @choices_summary = page.choices.summary
          @ssh_access_note = page.tailscale_ssh == "off" && page.choices.ssh_keys_only && page.choices.ssh_listen != "closed"
          @disks = page.disk_uses.map do |use|
            fullest = use.fullest
            Disk.new(use, fullest, fullest.try { |filesystem| use.over?(filesystem) } || false)
          end
          @disk_shortfall = page.disk_totals.try do |totals|
            totals.free_bytes.try do |free|
              shortage = totals.provisioned_bytes - totals.host_bytes - free
              shortage if shortage > 0
            end
          end
          report = page.hardware
          report ||= HardwarePresenter.load(row.id) unless page.fresh
          hardware = report.try(&.hardware)
          @hardware_text = HostPresenter.hardware_text(row.cpu_model || hardware.try(&.cpu_model), stats.try(&.cpu_count) || hardware.try(&.threads), hardware.try(&.memory_total_bytes) || stats.try { |current| current.memory_total_kb * 1024 }, hardware.try(&.sockets))
          @hardware_upgrade = row.behind_panel? && (row.cpu_model || hardware.try(&.cpu_model)).nil?
          @system_text = HostPresenter.system_text(row.os_name, row.kernel_running, row.arch)
          @uptime_since = stats.try { |current| now - current.uptime_seconds }
          @address = row.connected_from.try { |source| source if source.starts_with?("100.") } || row.address || "-"
          @reboot_due = page.reboot_required? || !HostPresenter.kernel_waiting(row.kernel_installed, row.kernel_running).nil?
          @panel_version = Hotdish.version_text
          @certificate_date = row.cert_not_after.try { |expires| Time.unix(expires).to_s("%Y-%m-%d") }
          @certificate_remaining = row.cert_not_after.try { |expires| expires < now ? "expired" : "in #{(expires - now) // 86400} days" }
          panel_mode = page.tab == "settings" ? Hotdish::Settings.string("vm.cpu_mode") : ""
          @cpu_default = Hotdish::VMs::Pending::CPU_LABELS[panel_mode]? || panel_mode
          network = stats.try { |current| current.network.reject { |entry| entry.interface == "lo" } }
          @receive = network.try(&.sum(&.rx_bps))
          @send = network.try(&.sum(&.tx_bps))
          outside = page.tab == "overview" ? Hotdish::VMs::Drift.last_report(row.id).try { |cached| cached[0].unknown_domains.size } || 0 : 0
          @attention = HostPresenter.attention(row, outside, stats.try { |current| !current.libvirtd_up } || false)
          health = page.health.to_h { |entry| {entry.name, entry} }
          @machines = page.vms.first(HostPresenter::VMS_SHOWN).map { |item| Machine.new(item, HostPresenter.health_note(health[item.vm.name]?)) }
          @remaining_machines = Math.max(page.vms.size - HostPresenter::VMS_SHOWN, 0)
          @headline_charts, @temperature_charts = page.charts.reject(&.detail).partition { |chart| chart.unit != "celsius" }
          @detail_charts = page.charts.select(&.detail)
          @temperatures = stats ? HostPresenter.temperature_chips(stats.temperatures) : [] of ChipTemps
          addresses = page.blocks.map { |block| Addresses.new(block, block.count("free"), block.addresses.size - block.count("excluded"), block.count("used") + block.count("reserved")) }
          @ipv4_blocks, @ipv6_blocks = addresses.partition { |item| !item.block.subnet.ipv6? }
          @choices = build_choices(page)
          @hardware_fields = hardware ? [{"Machine", HardwarePresenter.machine_text(hardware)}, {"BIOS", HardwarePresenter.bios_text(hardware)}, {"CPU", HardwarePresenter.cpu_text(hardware)}, {"Memory", HardwarePresenter.memory_text(hardware)}] : [] of {String, String?}
          @disk_types = hardware ? hardware.disks.to_h { |disk| {disk.name, HardwarePresenter.disk_type(disk)} } : {} of String => String
          @nic_speeds = hardware ? hardware.nics.to_h { |nic| {nic.name, HardwarePresenter.speed_text(nic)} } : {} of String => String
          @gpu_names = hardware ? hardware.gpus.to_h { |gpu| {gpu.address, HardwarePresenter.gpu_text(gpu)} } : {} of String => String
          @bandwidth_day_prefix = page.bandwidth.try(&.month_label.split(' ').first) || ""
        end

        private def build_choices(page : HostPage) : Array(Choice)
          policy = Hotdish::HostHardening::Policy
          Hotdish::HostHardening::Policy::LABELS.map do |key, label|
            options = case key
                      when "ssh_listen" then Hotdish::HostHardening::Policy::SSH_LISTEN_LABELS.to_a
                      when "firewall"   then Hotdish::HostHardening::Policy::FIREWALL_LABELS.to_a
                      else                   [{"true", "On"}, {"false", "Off"}]
                      end
            Choice.new(key, label, page.overrides[key]? || "default", policy.describe(key, page.panel_values[key]? || ""), options)
          end
        end
      end
    end
  end
end
