require "kemal"
require "json"
require "uri"
require "../helpers"
require "../../vms/service"
require "../../vms/service/guest"
require "../../vms/service/resize"

module Hotdish
  module Web
    module Params
      alias Fields = Hash(String, String | Array(String))

      record Resize, vcpus : Int32?, ram_mb : Int64?, disk_gb : Int64?, restart : Bool

      SIZE_PATTERN = /\A\s*(\d+(?:\.\d+)?)\s*([a-zA-Z]*)\s*\z/
      TRUE_VALUES  = ["1", "true", "on", "yes", "y"]
      FALSE_VALUES = ["0", "false", "off", "no", "n"]
      UNIT_MB      = {
        "k" => 1.0 / 1024, "kb" => 1.0 / 1024, "kib" => 1.0 / 1024,
        "m" => 1.0, "mb" => 1.0, "mib" => 1.0,
        "g" => 1024.0, "gb" => 1024.0, "gib" => 1024.0,
        "t" => 1_048_576.0, "tb" => 1_048_576.0, "tib" => 1_048_576.0,
      }

      def self.from_form(body : HTTP::Params) : Fields
        fields = Fields.new
        body.each do |key, value|
          if key.ends_with?("[]")
            name = key.rchop("[]")
            existing = fields[name]?
            list = existing.is_a?(Array(String)) ? existing : [] of String
            list << value
            fields[name] = list
          else
            fields[key] = value
          end
        end
        fields
      end

      def self.from_json(json : Hash(String, JSON::Any)) : Fields
        fields = Fields.new
        json.each do |key, value|
          if items = value.as_a?
            fields[key] = items.compact_map { |item| scalar(item) }
          elsif text = scalar(value)
            fields[key] = text
          end
        end
        fields
      end

      def self.from_request(env : HTTP::Server::Context) : Fields
        fields = from_form(env.params.body)
        from_json(env.params.json.transform_values { |value| JSON::Any.new(value) }).each { |key, value| fields[key] = value }
        fields
      end

      private def self.scalar(value : JSON::Any) : String?
        case raw = value.raw
        when String
          raw
        when Int64, Float64, Bool
          raw.to_s
        end
      end

      def self.text(fields : Fields, *keys : String) : String?
        keys.each do |key|
          value = fields[key]?
          next unless value.is_a?(String)
          stripped = value.strip
          return stripped unless stripped.empty?
        end
        nil
      end

      def self.list(fields : Fields, key : String) : Array(String)?
        case value = fields[key]?
        when Array(String)
          value.map(&.strip).reject(&.empty?)
        when String
          value.split(',').map(&.strip).reject(&.empty?)
        end
      end

      def self.int(raw : String?, label : String) : Int64?
        text = raw.try(&.strip)
        return if text.nil? || text.empty?
        text.to_i64? || raise Hotdish::VMs::ValidationError.new("#{label} must be a whole number")
      end

      def self.int32(raw : String?, label : String) : Int32?
        value = int(raw, label)
        return unless value
        raise Hotdish::VMs::ValidationError.new("#{label} is out of range") if value < 0 || value > 1_000_000
        value.to_i32
      end

      def self.bool(raw : String?, default : Bool) : Bool
        text = raw.try(&.strip.downcase)
        return default if text.nil? || text.empty?
        return true if TRUE_VALUES.includes?(text)
        return false if FALSE_VALUES.includes?(text)
        raise Hotdish::VMs::ValidationError.new("#{raw} isn't a yes or no value")
      end

      def self.size_mb(raw : String, default_unit : String, label : String) : Float64
        match = SIZE_PATTERN.match(raw)
        raise Hotdish::VMs::ValidationError.new("#{label} should look like 4G or 512M") unless match
        unit = match[2].downcase
        unit = default_unit if unit.empty?
        factor = UNIT_MB[unit]? || raise Hotdish::VMs::ValidationError.new("#{label} should look like 4G or 512M")
        value = match[1].to_f * factor
        raise Hotdish::VMs::ValidationError.new("#{label} must be more than zero") unless value > 0
        raise Hotdish::VMs::ValidationError.new("#{label} is too large") if value > 1.0e9
        value
      end

      def self.ram_mb(raw : String?) : Int64?
        text = raw.try(&.strip)
        return if text.nil? || text.empty?
        size_mb(text, "m", "RAM").round.to_i64
      end

      def self.disk_gb(raw : String?) : Int64?
        text = raw.try(&.strip)
        return if text.nil? || text.empty?
        (size_mb(text, "g", "Disk") / 1024).ceil.to_i64
      end

      def self.mb_label(mb : Int64) : String
        mb > 0 && mb % 1024 == 0 ? "#{mb // 1024}G" : "#{mb}M"
      end

      def self.gb_label(gb : Int64) : String
        "#{gb}G"
      end

      def self.size_text(mb : Int64) : String
        mb >= 1024 ? "#{(mb / 1024.0).round(1).to_s.chomp(".0")} GB" : "#{mb} MB"
      end

      def self.host_id(fields : Fields) : Int64?
        raw = text(fields, "host_id", "host")
        return unless raw
        return raw.to_i64 if raw.to_i64?
        Hotdish.db.reader.query_one?("SELECT id FROM hosts WHERE name = ?", raw, as: Int64) || raise Hotdish::VMs::ValidationError.new("there is no host named #{raw}")
      end

      def self.image_id(fields : Fields) : Int64?
        raw = text(fields, "image_id", "image")
        return unless raw
        return raw.to_i64 if raw.to_i64?
        Hotdish::VMs::Images.find_by_name?(raw).try(&.id) || raise Hotdish::VMs::ValidationError.new("there is no image named #{raw}")
      end

      def self.script_id(fields : Fields) : Int64?
        raw = text(fields, "script_id", "script")
        return if raw.nil? || raw.downcase == "none"
        return raw.to_i64 if raw.to_i64?
        Hotdish::VMs::Scripts.all.find { |script| script.name == raw }.try(&.id) || raise Hotdish::VMs::ValidationError.new("there is no startup script named #{raw}")
      end

      def self.address(fields : Fields) : String?
        return if text(fields, "address_mode") == "auto"
        value = text(fields, "address", "ip")
        return if value.nil? || value.downcase == "auto"
        value
      end

      def self.ssh_key_ids(fields : Fields) : Array(Int64)?
        items = list(fields, "ssh_key_ids")
        if items.nil?
          return text(fields, "ssh_keys_sent") ? [] of Int64 : nil
        end
        items.map { |item| item.to_i64? || raise Hotdish::VMs::ValidationError.new("#{item} isn't an SSH key id") }
      end

      def self.create(fields : Fields) : Hotdish::VMs::Service::CreateParams
        Hotdish::VMs::Service::CreateParams.new(
          name: text(fields, "name") || "",
          host_id: host_id(fields),
          image_id: image_id(fields),
          vcpus: int32(text(fields, "vcpus", "cpu", "cpus"), "vCPUs") || Hotdish::Settings.int("vm.vcpus"),
          ram_mb: ram_mb(text(fields, "ram_mb", "ram")) || Hotdish::Settings.int("vm.ram_mb").to_i64,
          disk_gb: disk_gb(text(fields, "disk_gb", "disk")) || Hotdish::Settings.int("vm.disk_gb").to_i64,
          address: address(fields),
          ssh_key_ids: ssh_key_ids(fields),
          script_id: script_id(fields),
          baseline: bool(text(fields, "baseline"), Hotdish::Settings.bool("vm.baseline_default")),
          protected: bool(text(fields, "protected"), true)
        )
      end

      def self.resize(fields : Fields) : Resize
        Resize.new(
          vcpus: int32(text(fields, "vcpus", "cpu", "cpus"), "vCPUs"),
          ram_mb: ram_mb(text(fields, "ram_mb", "ram")),
          disk_gb: disk_gb(text(fields, "disk_gb", "disk")),
          restart: bool(text(fields, "restart"), false)
        )
      end

      def self.confirm_name(fields : Fields) : String
        text(fields, "confirm_name", "typed_name", "name") || ""
      end
    end

    record HostRow,
      id : Int64,
      name : String,
      kind : String,
      status : String,
      last_seen_at : Int64?,
      stats : HostTypes::HostStats? = nil do
      def online? : Bool
        status == "online"
      end
    end

    record VmRow,
      vm : Hotdish::VMs::VM,
      host_name : String,
      image_name : String,
      state : String,
      stats : HostTypes::DomainStats?,
      last_backup : Int64?,
      next_backup : Int64?

    record FreeAddress, address : String, host_id : Int64, subnet : String
    record Spark, key : String, label : String, unit : String, points : Array(Float64)
    record ChartSpec, title : String, unit : String, series_json : String
    record BackupRow, id : Int64, kind : String, status : String, size_bytes : Int64?, duration_ms : Int64?, started_at : Int64
    record HistoryRow, ts : Int64, actor : String, action : String, summary : String, result : String
    record RunResult, command : String, exit_code : Int32, stdout : String, stderr : String, timed_out : Bool

    record CreateForm,
      name : String,
      host_id : Int64?,
      image_id : Int64?,
      vcpus : String,
      ram : String,
      disk : String,
      address : String?,
      ssh_key_ids : Array(Int64)?,
      script_id : Int64?,
      baseline : Bool,
      protected : Bool do
      def self.defaults : CreateForm
        image = Hotdish::VMs::Images.find_by_name?(Hotdish::Settings.string("vm.image")) || Hotdish::VMs::Images.enabled.first?
        new("", nil, image.try(&.id), Hotdish::Settings.int("vm.vcpus").to_s,
          Params.mb_label(Hotdish::Settings.int("vm.ram_mb").to_i64), Params.gb_label(Hotdish::Settings.int("vm.disk_gb").to_i64),
          nil, nil, nil, Hotdish::Settings.bool("vm.baseline_default"), true)
      end

      def self.from_fields(fields : Params::Fields) : CreateForm
        base = defaults
        ids = Params.list(fields, "ssh_key_ids").try(&.compact_map(&.to_i64?))
        ids = [] of Int64 if ids.nil? && Params.text(fields, "ssh_keys_sent")
        new(
          Params.text(fields, "name") || "",
          Params.text(fields, "host_id").try(&.to_i64?),
          Params.text(fields, "image_id").try(&.to_i64?) || base.image_id,
          Params.text(fields, "vcpus") || base.vcpus,
          Params.text(fields, "ram") || base.ram,
          Params.text(fields, "disk") || base.disk,
          Params.address(fields),
          ids,
          Params.text(fields, "script_id").try(&.to_i64?),
          (Params.bool(Params.text(fields, "baseline"), base.baseline) rescue base.baseline),
          (Params.bool(Params.text(fields, "protected"), true) rescue true)
        )
      end
    end

    class VmPage
      property vm : Hotdish::VMs::VM
      property tab : String
      property range : String
      property host_name : String = ""
      property image_name : String = ""
      property script_name : String? = nil
      property stats : HostTypes::DomainStats? = nil
      property state : String = "unknown"
      property active_job : Hotdish::Jobs::Job? = nil
      property failed_job : Hotdish::Jobs::Job? = nil
      property error : String? = nil
      property agent_dead : Bool = false
      property sparks : Array(Spark) = [] of Spark
      property charts : Array(ChartSpec) = [] of ChartSpec
      property console_text : String = ""
      property backups : Array(BackupRow) = [] of BackupRow
      property last_backup : Int64? = nil
      property next_backup : Int64? = nil
      property free_addresses : Array(FreeAddress) = [] of FreeAddress
      property ssh_keys : Array(Hotdish::SSHKeys::Key) = [] of Hotdish::SSHKeys::Key
      property history : Array(HistoryRow) = [] of HistoryRow
      property run : RunResult? = nil
      property run_command : String = ""

      def initialize(@vm : Hotdish::VMs::VM, @tab : String = "overview", @range : String = "1h")
      end
    end

    module VMPresenter
      TABS = [
        {"overview", "Overview"}, {"charts", "Charts"}, {"console", "Console"}, {"run", "Run command"},
        {"backups", "Backups"}, {"settings", "Settings"}, {"history", "History"},
      ]
      RANGES        = ["1h", "24h", "7d", "90d"]
      ADDRESS_LIMIT = 512

      def self.tab_keys : Array(String)
        TABS.map(&.[0])
      end

      def self.sentence(message : String?) : String
        text = (message || "that didn't work").strip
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

      def self.row(vm : Hotdish::VMs::VM, host_name : String, image_name : String) : VmRow
        stats = Monitoring.latest_vm(vm.name)
        last, following = Backups::Service.last_and_next(vm.id)
        VmRow.new(vm, host_name, image_name, state(vm, stats), stats, last, following)
      end

      def self.rows(vms : Array(Hotdish::VMs::VM)) : Array(VmRow)
        hosts = host_rows.to_h { |host| {host.id, host.name} }
        images = Hotdish::VMs::Images.all.to_h { |image| {image.id, image.name} }
        vms.map { |vm| row(vm, hosts[vm.host_id]? || "unknown", images[vm.image_id]? || "unknown") }
      end

      def self.json(row : VmRow)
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
        specs = [
          {"CPU", "percent", [{"cpu", "CPU"}]},
          {"Memory", "percent", [{"mem", "Memory"}]},
          {"Disk I/O", "bytes_per_second", [{"disk_read", "Read"}, {"disk_write", "Write"}]},
          {"Network", "bytes_per_second", [{"net_rx", "Receive"}, {"net_tx", "Send"}]},
        ]
        specs.map do |(title, unit, metrics)|
          series = metrics.map { |(metric, label)| {url: chart_url(vm, metric, range), label: label, metric: metric} }
          ChartSpec.new(title, unit, series.to_json)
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

      def self.history(vm_name : String) : Array(HistoryRow)
        Hotdish.db.reader.query_all(
          "SELECT ts, actor, action, details, result FROM audit_log WHERE target = ? OR target = ? ORDER BY id DESC LIMIT 100",
          vm_name, "vm:#{vm_name}"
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

      def self.page(vm : Hotdish::VMs::VM, tab : String, range : String) : VmPage
        tab = "overview" unless tab_keys.includes?(tab)
        range = "1h" unless RANGES.includes?(range)
        page = VmPage.new(vm, tab, range)
        page.host_name = host_rows.find { |host| host.id == vm.host_id }.try(&.name) || "unknown"
        page.image_name = Hotdish::VMs::Images.find?(vm.image_id).try(&.name) || "unknown"
        page.script_name = vm.script_id.try { |id| Hotdish::VMs::Scripts.find?(id).try(&.name) }
        page.stats = Monitoring.latest_vm(vm.name)
        page.state = state(vm, page.stats)
        jobs = Hotdish::Jobs.recent(20, vm.id)
        page.active_job = jobs.find { |job| !job.finished? }
        page.failed_job = jobs.find { |job| job.kind == "vm.create" } if vm.failed?
        case tab
        when "overview"
          page.sparks = sparks(vm)
        when "charts"
          page.charts = charts(vm, range)
        when "console"
          page.console_text = console_text(vm)
        when "backups"
          page.backups = backup_rows(vm.id)
          page.last_backup, page.next_backup = Backups::Service.last_and_next(vm.id)
        when "settings"
          page.free_addresses = free_addresses(vm.host_id)[0]
          page.ssh_keys = Hotdish::SSHKeys.all
        when "history"
          page.history = history(vm.name)
        end
        page
      end
    end

    module JobText
      LABELS = {
        "vm.create"    => "Creating VM",
        "vm.delete"    => "Deleting VM",
        "vm.cleanup"   => "Cleaning up VM",
        "vm.change_ip" => "Changing IP address",
        "vm.resize"    => "Resizing VM",
        "backup"       => "Backup",
        "restore"      => "Restore",
        "drill"        => "Restore drill",
      }

      def self.label(kind : String) : String
        LABELS[kind]? || kind.tr("._", "  ").capitalize
      end
    end

    module Routes
      module VMs
        extend Helpers

        def self.draw : Nil
          get "/vms" do |env|
            index(env)
          end

          get "/vms/new" do |env|
            new_page(env)
          end

          post "/vms" do |env|
            create(env)
          end

          get "/vms/:name" do |env|
            show(env)
          end

          post "/vms/:name/start" do |env|
            power(env, "start")
          end

          post "/vms/:name/stop" do |env|
            power(env, "stop")
          end

          post "/vms/:name/force-off" do |env|
            power(env, "force-off")
          end

          post "/vms/:name/reboot" do |env|
            power(env, "reboot")
          end

          post "/vms/:name/protect" do |env|
            protect(env)
          end

          post "/vms/:name/notes" do |env|
            notes(env)
          end

          post "/vms/:name/resize" do |env|
            resize(env)
          end

          post "/vms/:name/ip" do |env|
            change_ip(env)
          end

          post "/vms/:name/run" do |env|
            run(env)
          end

          post "/vms/:name/ssh-keys/:key_id/push" do |env|
            ssh_key(env, true)
          end

          post "/vms/:name/ssh-keys/:key_id/revoke" do |env|
            ssh_key(env, false)
          end

          post "/vms/:name/delete" do |env|
            delete(env)
          end

          post "/vms/:name/cleanup" do |env|
            cleanup(env)
          end

          get "/api/v1/vms" do |env|
            api(env) { {vms: VMPresenter.rows(Hotdish::VMs::Repo.all).map { |row| VMPresenter.json(row) }}.to_json }
          end

          get "/api/v1/vms/:name" do |env|
            api_vm(env) { |vm| {vm: vm_json(vm)}.to_json }
          end

          post "/api/v1/vms" do |env|
            api_create(env)
          end

          post "/api/v1/vms/:name/start" do |env|
            api_power(env, "start")
          end

          post "/api/v1/vms/:name/stop" do |env|
            api_power(env, "stop")
          end

          post "/api/v1/vms/:name/force-off" do |env|
            api_power(env, "force-off")
          end

          post "/api/v1/vms/:name/reboot" do |env|
            api_power(env, "reboot")
          end

          post "/api/v1/vms/:name/resize" do |env|
            api_vm(env) do |vm|
              change = Params.resize(Params.from_request(env))
              job_id = Hotdish::VMs::Service.resize(vm, change.vcpus, change.ram_mb, change.disk_gb, change.restart, actor(env))
              {ok: true, job_id: job_id, vm: vm_json(vm)}.to_json
            end
          end

          post "/api/v1/vms/:name/ip" do |env|
            api_vm(env) do |vm|
              job_id = Hotdish::VMs::Service.change_ip(vm, Params.address(Params.from_request(env)), actor(env))
              {job_id: job_id}.to_json
            end
          end

          post "/api/v1/vms/:name/exec" do |env|
            api_vm(env) do |vm|
              command = Params.text(Params.from_request(env), "command") || ""
              result = Hotdish::VMs::Service.run_command(vm, command, actor(env))
              {exit_code: result.exit_code, stdout: result.stdout, stderr: result.stderr, timed_out: result.timed_out}.to_json
            end
          end

          post "/api/v1/vms/:name/delete" do |env|
            api_vm(env) do |vm|
              job_id = Hotdish::VMs::Service.delete(vm, Params.confirm_name(Params.from_request(env)), actor(env))
              {job_id: job_id}.to_json
            end
          end

          post "/api/v1/vms/:name/cleanup" do |env|
            api_vm(env) do |vm|
              {job_id: Hotdish::VMs::Service.cleanup(vm, Params.confirm_name(Params.from_form(env.params.body)), actor(env))}.to_json
            end
          end

          post "/api/v1/vms/:name/protect" do |env|
            api_vm(env) do |vm|
              fields = Params.from_request(env)
              on = Params.bool(Params.text(fields, "protected"), true)
              Hotdish::VMs::Service.set_protected(vm, on, Params.text(fields, "confirm_name", "typed_name"), actor(env))
              {ok: true, vm: vm_json(vm)}.to_json
            end
          end
        end

        def self.error_status(error : Exception) : Int32
          case error
          when Hotdish::VMs::NotFoundError   then 404
          when Hotdish::VMs::ValidationError then 422
          when Hotdish::VMs::Error           then 409
          when Hotdish::Host::Error          then 502
          else                                    500
          end
        end

        def self.api(env : HTTP::Server::Context, & : -> String) : String
          env.response.content_type = "application/json"
          yield
        rescue error : Hotdish::VMs::CapacityError
          env.response.status_code = 409
          {error: error.message, reasons: error.reasons}.to_json
        rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
          env.response.status_code = error_status(error)
          {error: error.message || "that didn't work"}.to_json
        end

        def self.api_vm(env : HTTP::Server::Context, & : Hotdish::VMs::VM -> String) : String
          api(env) do
            yield Hotdish::VMs::Repo.find_by_name!(env.params.url["name"])
          end
        end

        def self.vm_json(vm : Hotdish::VMs::VM)
          current = Hotdish::VMs::Repo.find?(vm.id) || vm
          VMPresenter.json(VMPresenter.rows([current]).first)
        end

        def self.api_create(env : HTTP::Server::Context) : String
          api(env) do
            params = Params.create(Params.from_request(env))
            vm, job_id = Hotdish::VMs::Service.create(params, actor(env))
            env.response.status_code = 201
            {job_id: job_id, vm: vm_json(vm)}.to_json
          end
        end

        def self.api_power(env : HTTP::Server::Context, action : String) : String
          api_vm(env) do |vm|
            run_power(vm, action, env)
            {ok: true, vm: vm_json(vm)}.to_json
          end
        end

        def self.run_power(vm : Hotdish::VMs::VM, action : String, env : HTTP::Server::Context) : Nil
          case action
          when "start"     then Hotdish::VMs::Service.start(vm, actor(env))
          when "stop"      then Hotdish::VMs::Service.stop(vm, actor(env))
          when "force-off" then Hotdish::VMs::Service.force_off(vm, actor(env))
          when "reboot"    then Hotdish::VMs::Service.reboot(vm, actor(env))
          end
        end

        def self.back_path(env : HTTP::Server::Context, vm : Hotdish::VMs::VM) : String
          tab = env.params.body["tab"]?
          tab && tab != "overview" && VMPresenter.tab_keys.includes?(tab) ? "/vms/#{vm.name}?tab=#{tab}" : "/vms/#{vm.name}"
        end

        def self.with_vm(env : HTTP::Server::Context, & : Hotdish::VMs::VM -> String) : String
          name = env.params.url["name"]
          vm = Hotdish::VMs::Repo.find_by_name?(name)
          return redirect_with(env, "/vms", "error", "No VM is named #{name}.") unless vm
          begin
            yield vm
          rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
            Log.for("vms").warn { "#{vm.name}: #{error.message}" }
            redirect_with(env, back_path(env, vm), "error", VMPresenter.sentence(error.message))
          end
        end

        def self.index(env : HTTP::Server::Context) : String
          title = "VMs"
          nav = "vms"
          hosts = VMPresenter.host_rows
          state_filter = env.params.query["state"]?.try(&.strip) || ""
          host_filter = env.params.query["host"]?.try(&.to_i64?)
          all_rows = VMPresenter.rows(Hotdish::VMs::Repo.all)
          states = all_rows.map(&.state).uniq!.sort!
          rows = all_rows.select do |row|
            (state_filter.empty? || row.state == state_filter) && (host_filter.nil? || row.vm.host_id == host_filter)
          end
          filtered = !state_filter.empty? || !host_filter.nil?
          env.set "scripts", "js/vms.js"
          render "src/views/vms/index.ecr", "src/views/layout.ecr"
        end

        def self.new_page(env : HTTP::Server::Context, form : CreateForm = CreateForm.defaults, errors : Array(String) = [] of String) : String
          title = "New VM"
          nav = "vms"
          hosts = VMPresenter.host_rows
          images = Hotdish::VMs::Images.enabled
          saved_scripts = Hotdish::VMs::Scripts.all.reject(&.builtin?)
          keys = Hotdish::SSHKeys.all
          free_addresses, ip_truncated = VMPresenter.free_addresses(nil)
          env.set "scripts", "js/vms.js"
          render "src/views/vms/new.ecr", "src/views/layout.ecr"
        end

        def self.create(env : HTTP::Server::Context) : String
          fields = Params.from_form(env.params.body)
          begin
            params = Params.create(fields)
            vm, _job_id = Hotdish::VMs::Service.create(params, actor(env))
            redirect_with(env, "/vms/#{vm.name}", "success", "Creating #{vm.name}.")
          rescue error : Hotdish::VMs::CapacityError
            env.response.status_code = 409
            new_page(env, CreateForm.from_fields(fields), error.reasons.map { |reason| VMPresenter.sentence(reason) })
          rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
            Log.for("vms").warn { "couldn't create a VM: #{error.message}" }
            env.response.status_code = error_status(error)
            new_page(env, CreateForm.from_fields(fields), [VMPresenter.sentence(error.message)])
          end
        end

        def self.show(env : HTTP::Server::Context, error : String? = nil, agent_dead : Bool = false, run : RunResult? = nil, run_command : String = "", forced_tab : String? = nil) : String
          name = env.params.url["name"]
          vm = Hotdish::VMs::Repo.find_by_name?(name)
          return redirect_with(env, "/vms", "error", "No VM is named #{name}.") unless vm
          page = VMPresenter.page(vm, forced_tab || env.params.query["tab"]? || "overview", env.params.query["range"]? || "1h")
          page.error = error
          page.agent_dead = agent_dead
          page.run = run
          page.run_command = run_command
          title = vm.name
          nav = "vms"
          env.set "scripts", "vendor/uplot/uPlot.iife.min.js js/charts.js js/vms.js"
          render "src/views/vms/show.ecr", "src/views/layout.ecr"
        end

        def self.power(env : HTTP::Server::Context, action : String) : String
          with_vm(env) do |vm|
            run_power(vm, action, env)
            message = case action
                      when "start"     then "Starting #{vm.name}."
                      when "stop"      then "Shutting down #{vm.name}."
                      when "force-off" then "Forced #{vm.name} off."
                      else                  "Rebooting #{vm.name}."
                      end
            redirect_with(env, back_path(env, vm), "success", message)
          end
        end

        def self.protect(env : HTTP::Server::Context) : String
          with_vm(env) do |vm|
            fields = Params.from_form(env.params.body)
            on = Params.bool(Params.text(fields, "protected"), true)
            Hotdish::VMs::Service.set_protected(vm, on, Params.text(fields, "confirm_name"), actor(env))
            redirect_with(env, back_path(env, vm), "success", on ? "#{vm.name} is protected. Stop, force off, reinstall, delete, restore in place and snapshot roll-back are blocked until you turn protection off." : "Protection is off on #{vm.name}. Everything protection blocked works on it again.")
          end
        end

        def self.notes(env : HTTP::Server::Context) : String
          with_vm(env) do |vm|
            Hotdish::VMs::Service.update_notes(vm, env.params.body["notes"]? || "", actor(env))
            redirect_with(env, back_path(env, vm), "success", "Saved the notes for #{vm.name}.")
          end
        end

        def self.resize(env : HTTP::Server::Context) : String
          with_vm(env) do |vm|
            change = Params.resize(Params.from_form(env.params.body))
            job_id = Hotdish::VMs::Service.resize(vm, change.vcpus, change.ram_mb, change.disk_gb, change.restart, actor(env))
            if job_id
              redirect_with(env, "/jobs/#{job_id}", "success", "Resized #{vm.name}. Restarting it now.")
            else
              redirect_with(env, back_path(env, vm), "success", "Saved. vCPU and RAM changes apply the next time #{vm.name} restarts.")
            end
          end
        end

        def self.change_ip(env : HTTP::Server::Context) : String
          name = env.params.url["name"]
          vm = Hotdish::VMs::Repo.find_by_name?(name)
          return redirect_with(env, "/vms", "error", "No VM is named #{name}.") unless vm
          begin
            job_id = Hotdish::VMs::Service.change_ip(vm, Params.address(Params.from_form(env.params.body)), actor(env))
            redirect_with(env, "/vms/#{vm.name}", "success", "Changing the address of #{vm.name} (job #{job_id}).")
          rescue error : Hotdish::VMs::AgentDeadError
            env.response.status_code = 409
            show(env, VMPresenter.sentence(error.message), true, forced_tab: "settings")
          rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
            redirect_with(env, back_path(env, vm), "error", VMPresenter.sentence(error.message))
          end
        end

        def self.run(env : HTTP::Server::Context) : String
          name = env.params.url["name"]
          vm = Hotdish::VMs::Repo.find_by_name?(name)
          return redirect_with(env, "/vms", "error", "No VM is named #{name}.") unless vm
          command = env.params.body["command"]? || ""
          begin
            result = Hotdish::VMs::Service.run_command(vm, command, actor(env))
            outcome = RunResult.new(command, result.exit_code, result.stdout, result.stderr, result.timed_out)
            show(env, run: outcome, run_command: command, forced_tab: "run")
          rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
            env.response.status_code = error_status(error)
            show(env, VMPresenter.sentence(error.message), run_command: command, forced_tab: "run")
          end
        end

        def self.ssh_key(env : HTTP::Server::Context, push : Bool) : String
          with_vm(env) do |vm|
            key_id = env.params.url["key_id"].to_i64? || raise Hotdish::VMs::ValidationError.new("that isn't an SSH key")
            key = Hotdish::SSHKeys.find?(key_id)
            if push
              Hotdish::VMs::Service.push_ssh_key(vm, key_id, actor(env))
              redirect_with(env, back_path(env, vm), "success", "Added #{key.try(&.name) || "the key"} to #{vm.name}.")
            else
              Hotdish::VMs::Service.revoke_ssh_key(vm, key_id, actor(env))
              redirect_with(env, back_path(env, vm), "success", "Removed #{key.try(&.name) || "the key"} from #{vm.name}.")
            end
          end
        end

        def self.delete(env : HTTP::Server::Context) : String
          with_vm(env) do |vm|
            job_id = Hotdish::VMs::Service.delete(vm, Params.confirm_name(Params.from_form(env.params.body)), actor(env))
            redirect_with(env, "/jobs/#{job_id}", "success", "Deleting #{vm.name}.")
          end
        end

        def self.cleanup(env : HTTP::Server::Context) : String
          with_vm(env) do |vm|
            job_id = Hotdish::VMs::Service.cleanup(vm, Params.confirm_name(Params.from_form(env.params.body)), actor(env))
            redirect_with(env, "/jobs/#{job_id}", "success", "Cleaning up #{vm.name}.")
          end
        end
      end
    end
  end
end
