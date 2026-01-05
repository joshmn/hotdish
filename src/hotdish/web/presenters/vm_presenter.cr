require "uri"
require "http/params"
require "./records"
require "./vm_page"
require "./job_text"
require "./bandwidth_presenter"
require "../../vms/service"
require "../../hosts"
require "../../snapshots"

module Hotdish
  module Web
    module VMPresenter
      TABS = [
        {"overview", "Overview"}, {"charts", "Monitoring"}, {"bandwidth", "Bandwidth"}, {"console", "Console"}, {"run", "Run command"},
        {"backups", "Backups"}, {"snapshots", "Snapshots"}, {"settings", "Settings"}, {"history", "History"},
      ]
      RANGES  = ["5m", "1h", "24h", "7d", "30d"]
      PERIODS = {"5m" => "Last 5 minutes", "1h" => "Last hour", "24h" => "Last 24 hours", "7d" => "Last 7 days", "30d" => "Last 30 days"}
      CHARTS  = [
        {"CPU usage", "percent", "cpu"},
        {"Memory usage", "percent", "mem"},
        {"Network received", "bytes_per_second", "net_rx"},
        {"Network sent", "bytes_per_second", "net_tx"},
        {"Disk read", "bytes_per_second", "disk_read"},
        {"Disk write", "bytes_per_second", "disk_write"},
      ]
      ADDRESS_LIMIT  = 512
      OUTPUT_SNIPPET = 500

      def self.path(name : String, suffix : String = "") : String
        "/vms/#{URI.encode_path_segment(name)}#{suffix}"
      end

      def self.tab_keys : Array(String)
        TABS.map(&.[0])
      end

      def self.sentence(message : String?) : String
        text = (message || "no reason was given").strip
        return text if text.empty?
        text = text[0].upcase + text[1..]
        text.ends_with?('.') || text.ends_with?('?') ? text : "#{text}."
      end

      def self.state(vm : Hotdish::VMs::VM, stats : HostTypes::DomainStats?) : String
        return vm.status unless vm.ready?
        stats ? stats.state.to_s.underscore : "unknown"
      end

      def self.host_rows(with_stats : Bool = false) : Array(HostRow)
        rows = Hotdish.db.reader.query_all("SELECT id, name, kind, status, last_seen_at FROM hosts ORDER BY id") do |rs|
          {rs.read(Int64), rs.read(String), rs.read(String), rs.read(String), rs.read(Int64?)}
        end
        rows.map do |(id, name, kind, status, seen)|
          HostRow.new(id, name, kind, status, seen, with_stats ? Monitoring.latest_host(id) : nil)
        end
      end

      def self.rows(vms : Array(Hotdish::VMs::VM)) : Array(VmRow)
        hosts = host_rows.to_h { |host| {host.id, host.name} }
        images = Hotdish::VMs::Images.all.to_h { |image| {image.id, image.name} }
        times = Backups::Service.last_and_next_all(vms.map(&.id))
        vms.map do |vm|
          stats = Monitoring.latest_vm(vm.name)
          last, following = times[vm.id]? || {nil.as(Int64?), nil.as(Int64?)}
          VmRow.new(vm, hosts[vm.host_id]? || "unknown", images[vm.image_id]? || "unknown", state(vm, stats), stats, last, following)
        end
      end

      def self.json(row : VmRow) : NamedTuple
        vm = row.vm
        stats = row.stats
        {
          id:              vm.id,
          name:            vm.name,
          uuid:            vm.uuid,
          host_id:         vm.host_id,
          host:            row.host_name,
          image_id:        vm.image_id,
          image:           row.image_name,
          script_id:       vm.script_id,
          script_ids:      Hotdish::VMs::Scripts.for_vm(vm.id).map(&.id),
          baseline:        vm.baseline?,
          protected:       vm.protected?,
          status:          vm.status,
          state:           row.state,
          desired_state:   vm.desired_state,
          ip_address:      vm.ip_address,
          tailscale_ip:    vm.tailscale_ip,
          vcpus:           vm.vcpus,
          ram_mb:          vm.ram_mb,
          disk_gb:         vm.disk_gb,
          mac:             vm.mac,
          username:        vm.username,
          notes:           vm.notes,
          created_at:      vm.created_at,
          updated_at:      vm.updated_at,
          cpu_percent:     stats.try(&.cpu_percent),
          memory_used_kb:  stats.try(&.memory_used_kb),
          memory_total_kb: stats.try(&.memory_total_kb),
          last_backup_at:  row.last_backup,
          next_backup_at:  row.next_backup,
        }
      end

      def self.free_addresses(host_id : Int64?) : {Array(FreeAddress), Bool}
        found = [] of FreeAddress
        truncated = false
        Hotdish::VMs::IpPool.subnets(host_id).group_by(&.host_id).each do |owner, subnets|
          taken = 0
          subnets.each do |subnet|
            if taken >= ADDRESS_LIMIT
              truncated = true
              break
            end
            Hotdish::VMs::IpPool.addresses(subnet.id).each do |address|
              next unless address.free?
              if taken >= ADDRESS_LIMIT
                truncated = true
                break
              end
              found << FreeAddress.new(address.address, owner, subnet.cidr)
              taken += 1
            end
          end
        end
        {found, truncated}
      end

      def self.series(vm : Hotdish::VMs::VM, metrics : Array(String), span : Time::Span) : Array(Float64)
        merged = Hash(Int64, Float64).new(0.0)
        metrics.each do |metric|
          Monitoring.history(vm.host_id, "vm:#{vm.name}", metric, span).each { |(ts, value)| merged[ts] += value }
        end
        merged.keys.sort.map { |ts| merged[ts] }
      end

      def self.sparks(vm : Hotdish::VMs::VM) : Array(Spark)
        hour = 1.hour
        [
          Spark.new("cpu", "CPU", "percent", series(vm, ["cpu"], hour)),
          Spark.new("mem", "Memory", "percent", series(vm, ["mem"], hour)),
          Spark.new("disk", "Disk I/O", "rate", series(vm, ["disk_read", "disk_write"], hour)),
          Spark.new("net", "Network", "rate", series(vm, ["net_rx", "net_tx"], hour)),
        ]
      end

      def self.chart_url(vm : Hotdish::VMs::VM, metric : String, range : String) : String
        query = HTTP::Params.encode({"host_id" => vm.host_id.to_s, "subject" => "vm:#{vm.name}", "metric" => metric, "range" => range})
        "/api/v1/metrics?#{query}"
      end

      def self.charts(vm : Hotdish::VMs::VM, range : String) : Array(ChartSpec)
        CHARTS.map do |(title, unit, metric)|
          ChartSpec.new(title, unit, [{url: chart_url(vm, metric, range), label: title, metric: metric}].to_json)
        end
      end

      def self.details_summary(raw : String) : String
        parsed = JSON.parse(raw).as_h?
        return "" unless parsed
        text = parsed.map { |key, value| "#{key}: #{value.as_s? || value.to_s}" }.join(", ")
        text.size > 200 ? "#{text[0, 200]}..." : text
      rescue JSON::ParseException
        ""
      end

      def self.history(vm_name : String, since : Int64) : Array(HistoryRow)
        Hotdish.db.reader.query_all(
          "SELECT ts, actor, action, details, result FROM audit_log WHERE (target = ? OR target = ?) AND ts >= ? ORDER BY id DESC LIMIT 100",
          vm_name, "vm:#{vm_name}", since
        ) do |rs|
          HistoryRow.new(rs.read(Int64), rs.read(String), rs.read(String), details_summary(rs.read(String)), rs.read(String))
        end
      end

      def self.backup_rows(vm_id : Int64) : Array(BackupRow)
        Backups::Service.list(vm_id).first(10).map do |backup|
          BackupRow.new(backup.id, backup.kind, backup.status, backup.size_bytes, backup.duration_ms, backup.started_at)
        end
      end

      def self.console_text(vm : Hotdish::VMs::VM) : String
        host = Hotdish::Hosts.get?(vm.host_id)
        return "" unless host
        host.console_log(vm.name, 16384)
      rescue Hotdish::Host::Error
        ""
      end

      def self.run_summary(result : HostTypes::ExecResult) : String
        output = (result.stdout + result.stderr).strip
        output = "#{output[0, OUTPUT_SNIPPET]}..." if output.size > OUTPUT_SNIPPET
        head = result.timed_out ? "Timed out (exit code #{result.exit_code})." : "Exit code #{result.exit_code}."
        output.empty? ? head : "#{head} #{output}"
      end

      def self.load_snapshots(page : VmPage, vm : Hotdish::VMs::VM) : Nil
        page.snapshots = Hotdish::Snapshots::Service.list(vm)
        page.snapshots_frozen = Hotdish::Snapshots::Service.frozen?(vm)
      rescue error : Hotdish::Host::Error | Hotdish::VMs::Error
        page.snapshot_error = sentence(error.message)
      end

      def self.page(vm : Hotdish::VMs::VM, tab : String, range : String, month : String? = nil) : VmPage
        tab = "overview" unless tab_keys.includes?(tab)
        range = "1h" unless RANGES.includes?(range)
        page = VmPage.new(vm, tab, range)
        page.host_name = host_rows.find { |host| host.id == vm.host_id }.try(&.name) || "unknown"
        page.image_name = Hotdish::VMs::Images.find?(vm.image_id).try(&.name) || "unknown"
        page.script_names = Hotdish::VMs::Scripts.for_vm(vm.id).map(&.name)
        page.stats = Monitoring.latest_vm(vm.name)
        page.state = state(vm, page.stats)
        jobs = Hotdish::Jobs.recent(20, vm.id)
        page.active_job = jobs.find { |job| !job.finished? }
        if vm.failed?
          page.failed_job = jobs.find { |job| job.status == "failed" }
          page.ssh_keys = Hotdish::SSHKeys.all
          page.images = Hotdish::VMs::Images.enabled
          page.saved_scripts = Hotdish::VMs::Scripts.all.reject(&.builtin?)
          page.script_ids = Hotdish::VMs::Scripts.for_vm(vm.id).map(&.id)
        end
        case tab
        when "overview"
          page.sparks = sparks(vm)
        when "charts"
          page.charts = charts(vm, range)
        when "bandwidth"
          page.bandwidth = BandwidthPresenter.view(vm.host_id, "vm:#{vm.name}", month)
        when "console"
          page.console_text = console_text(vm)
        when "backups"
          page.backups = backup_rows(vm.id)
          page.last_backup, page.next_backup = Backups::Service.last_and_next_all([vm.id])[vm.id]? || {nil.as(Int64?), nil.as(Int64?)}
        when "snapshots"
          load_snapshots(page, vm)
        when "settings"
          page.free_addresses = free_addresses(vm.host_id)[0]
          page.ssh_keys = Hotdish::SSHKeys.all
          page.images = Hotdish::VMs::Images.enabled
          page.saved_scripts = Hotdish::VMs::Scripts.all.reject(&.builtin?)
          page.script_ids = Hotdish::VMs::Scripts.for_vm(vm.id).map(&.id)
          page.addresses = Hotdish::VMs::IpPool.addresses_for(vm.id)
          page.private_networks = Hotdish::PrivateNetworks::Repo.memberships(vm.id).map do |member|
            PrivateMembership.new(member.network_id, Hotdish::PrivateNetworks::Repo.find?(member.network_id).try(&.name) || "Private network #{member.network_id}", member.address)
          end
        when "run"
          page.saved_scripts = Hotdish::VMs::Scripts.all
        when "history"
          page.history = history(vm.name, vm.created_at)
        end
        page
      end
    end
  end
end
