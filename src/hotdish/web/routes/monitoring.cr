require "json"
require "../helpers"
require "../../monitoring/monitoring"

module Hotdish
  module Web
    module Routes
      module Monitoring
        extend Helpers

        PAGE_SIZE      = 25
        CHART_SCRIPTS  = "vendor/uplot/uPlot.iife.min.js js/charts.js js/monitoring.js"
        CHART_STYLES   = "vendor/uplot/uPlot.min.css"
        PAGE_SCRIPTS   = "js/monitoring.js"
        SUBJECT_FORMAT = /\Avm:[A-Za-z0-9][A-Za-z0-9_.-]*\z/

        TABS = [
          {"alerts", "Alerts", "/monitoring"},
          {"rules", "Rules", "/monitoring/rules"},
          {"channels", "Channels", "/monitoring/channels"},
          {"checks", "Checks", "/monitoring/checks"},
          {"host", "Host", "/monitoring/host"},
        ]

        CHARTS = [
          {"CPU", "percent", [{"cpu", "CPU"}]},
          {"Memory", "percent", [{"mem", "Used"}]},
          {"Load, 1 minute", "number", [{"load1", "Load"}]},
          {"Disk I/O", "bytes_per_second", [{"disk_read", "Read"}, {"disk_write", "Write"}]},
          {"Network", "bytes_per_second", [{"net_rx", "Receive"}, {"net_tx", "Transmit"}]},
        ]

        record HostRow, id : Int64, name : String, status : String
        record VMHealth, name : String, desired : String, state : String, agent : String, tailscale : String

        def self.draw : Nil
          draw_pages
          draw_actions
          draw_api
        end

        def self.draw_pages : Nil
          get "/monitoring" { |env| page_alerts(env) }
          get "/monitoring/rules" { |env| page_rules(env) }
          get "/monitoring/channels" { |env| page_channels(env) }
          get "/monitoring/checks" { |env| page_checks(env) }
          get "/monitoring/checks/:id/edit" do |env|
            check = env.params.url["id"].to_i64?.try { |id| Hotdish::Monitoring::Checks.find(id) }
            next redirect_with(env, "/monitoring/checks", "error", "No check with that ID.") unless check
            page_check_edit(env, check)
          end
          get "/monitoring/host" { |env| page_host(env) }
        end

        def self.draw_actions : Nil
          post "/monitoring/alerts/:id/ack" do |env|
            id = env.params.url["id"].to_i64?
            if id && Hotdish::Monitoring::Alerts.acknowledge(id, actor(env))
              redirect_with(env, "/monitoring", "success", "Alert acknowledged.")
            else
              redirect_with(env, "/monitoring", "error", "That alert already cleared, or it doesn't exist.")
            end
          end

          post "/monitoring/rules" do |env|
            save_rules(env)
          end

          post "/monitoring/channels" do |env|
            body = env.params.body
            begin
              channel = Hotdish::Monitoring::AlertChannels.create(body["name"]? || "", body["type"]? || "", body["target"]? || "", actor(env))
              redirect_with(env, "/monitoring/channels", "success", "Added the #{channel.name} channel.")
            rescue error : Hotdish::Monitoring::ValidationError
              page_channels(env, error.message, form_values(env))
            end
          end

          post "/monitoring/channels/:id/test" do |env|
            id = env.params.url["id"].to_i64? || 0_i64
            begin
              response = Hotdish::Monitoring::AlertChannels.test(id, actor(env))
              redirect_with(env, "/monitoring/channels", "success", "Sent a test message. #{response.byte_slice(0, 200)}")
            rescue error : Hotdish::Monitoring::Error | Hotdish::Mailer::Error
              redirect_with(env, "/monitoring/channels", "error", "The test failed. #{(error.message || "").byte_slice(0, 300)}")
            end
          end

          post "/monitoring/channels/:id/toggle" do |env|
            id = env.params.url["id"].to_i64? || 0_i64
            channel = Hotdish::Monitoring::AlertChannels.find(id)
            if channel
              Hotdish::Monitoring::AlertChannels.set_enabled(id, !channel.enabled, actor(env))
              redirect_with(env, "/monitoring/channels", "success", "#{channel.enabled ? "Paused" : "Resumed"} #{channel.name}.")
            else
              redirect_with(env, "/monitoring/channels", "error", "No channel with that ID.")
            end
          end

          post "/monitoring/channels/:id/delete" do |env|
            id = env.params.url["id"].to_i64? || 0_i64
            if Hotdish::Monitoring::AlertChannels.delete(id, actor(env))
              redirect_with(env, "/monitoring/channels", "success", "Removed the channel.")
            else
              redirect_with(env, "/monitoring/channels", "error", "No channel with that ID.")
            end
          end

          post "/monitoring/checks" do |env|
            begin
              input = check_input(env)
              check = Hotdish::Monitoring::Checks.create(input[:vm_id], input[:kind], input[:target], input[:expected_status], input[:interval], actor(env))
              redirect_with(env, "/monitoring/checks", "success", "Added a check on #{check.vm_name} (#{check.kind.upcase}).")
            rescue error : Hotdish::Monitoring::ValidationError
              page_checks(env, error.message, form_values(env))
            end
          end

          post "/monitoring/checks/:id/update" do |env|
            id = env.params.url["id"].to_i64? || 0_i64
            existing = Hotdish::Monitoring::Checks.find(id)
            next redirect_with(env, "/monitoring/checks", "error", "No check with that ID.") unless existing
            begin
              input = check_input(env)
              Hotdish::Monitoring::Checks.update(id, input[:vm_id], input[:kind], input[:target], input[:expected_status], input[:interval], actor(env))
              redirect_with(env, "/monitoring/checks", "success", "Saved the check.")
            rescue error : Hotdish::Monitoring::ValidationError
              page_check_edit(env, existing, error.message, form_values(env))
            end
          end

          post "/monitoring/checks/:id/toggle" do |env|
            id = env.params.url["id"].to_i64? || 0_i64
            check = Hotdish::Monitoring::Checks.find(id)
            if check
              Hotdish::Monitoring::Checks.set_enabled(id, !check.enabled, actor(env))
              redirect_with(env, "/monitoring/checks", "success", "#{check.enabled ? "Paused" : "Resumed"} the check on #{check.vm_name}.")
            else
              redirect_with(env, "/monitoring/checks", "error", "No check with that ID.")
            end
          end

          post "/monitoring/checks/:id/delete" do |env|
            id = env.params.url["id"].to_i64? || 0_i64
            if Hotdish::Monitoring::Checks.delete(id, actor(env))
              redirect_with(env, "/monitoring/checks", "success", "Removed the check.")
            else
              redirect_with(env, "/monitoring/checks", "error", "No check with that ID.")
            end
          end
        end

        def self.draw_api : Nil
          get "/api/v1/metrics" do |env|
            query = env.params.query
            subject = query["subject"]? || "host"
            metric = query["metric"]? || ""
            range = Hotdish::Monitoring::RANGES[query["range"]? || "1h"]?
            host_id = query["host_id"]?.try(&.to_i64?)
            valid_metrics = subject == "host" ? Hotdish::Monitoring::Store::HOST_METRICS : Hotdish::Monitoring::Store::VM_METRICS
            if subject != "host" && !subject.matches?(SUBJECT_FORMAT)
              next json_error(env, 400, "subject must be host or vm:<name>")
            end
            next json_error(env, 400, "unknown metric") unless valid_metrics.includes?(metric)
            next json_error(env, 400, "range must be 1h, 24h, 7d or 90d") unless range
            if subject != "host"
              vm_host = Hotdish.db.reader.query_one?("SELECT host_id FROM vms WHERE name = ?", subject.lchop("vm:"), as: Int64)
              next json_error(env, 404, "no VM with that name") unless vm_host
              host_id ||= vm_host
            end
            next json_error(env, 400, "host_id is required") unless host_id
            env.response.content_type = "application/json"
            {points: Hotdish::Monitoring.history(host_id, subject, metric, range)}.to_json
          end

          get "/api/v1/alerts" do |env|
            query = env.params.query
            limit = (query["limit"]?.try(&.to_i?) || 50).clamp(1, 500)
            offset = {query["offset"]?.try(&.to_i?) || 0, 0}.max
            alerts = case query["status"]? || "firing"
                     when "firing"   then Hotdish::Monitoring::Alerts.firing
                     when "resolved" then Hotdish::Monitoring::Alerts.history(limit, offset)
                     when "all"      then Hotdish::Monitoring::Alerts.firing + Hotdish::Monitoring::Alerts.history(limit, offset)
                     else                 nil
                     end
            next json_error(env, 400, "status must be firing, resolved or all") unless alerts
            env.response.content_type = "application/json"
            {alerts: alerts}.to_json
          end

          post "/api/v1/alerts/:id/ack" do |env|
            id = env.params.url["id"].to_i64?
            next json_error(env, 404, "no alert with that ID") unless id
            next json_error(env, 404, "no alert with that ID") unless Hotdish::Monitoring::Alerts.find(id)
            next json_error(env, 409, "that alert isn't firing") unless Hotdish::Monitoring::Alerts.acknowledge(id, actor(env))
            env.response.content_type = "application/json"
            {ok: true, alert: Hotdish::Monitoring::Alerts.find(id)}.to_json
          end

          get "/api/v1/host/:id/stats" do |env|
            id = env.params.url["id"].to_i64?
            stats = id.try { |value| Hotdish::Monitoring.latest_host(value) }
            next json_error(env, 404, "that host hasn't reported any samples yet") unless stats
            env.response.content_type = "application/json"
            stats.to_json
          end
        end

        def self.json_error(env : HTTP::Server::Context, status : Int32, message : String) : String
          env.response.status_code = status
          env.response.content_type = "application/json"
          env.response.print({error: message}.to_json)
          env.response.close
          ""
        end

        def self.header_html(active : String) : String
          links = TABS.join { |(key, label, path)| tab_link(label, path, key == active) }
          <<-HTML
          <div class="d-flex flex-wrap align-items-center gap-2 mb-3">
            <h1 class="mb-0">Monitoring</h1>
          </div>
          <ul class="nav nav-underline border-bottom mb-2">#{links}</ul>
          HTML
        end

        def self.form_values(env : HTTP::Server::Context) : Hash(String, String)
          values = {} of String => String
          env.params.body.each { |key, value| values[key] = value unless key == "_csrf" }
          values
        end

        def self.check_input(env : HTTP::Server::Context) : NamedTuple(vm_id: Int64, kind: String, target: String, expected_status: Int32?, interval: Int32)
          body = env.params.body
          vm_id = body["vm_id"]?.try(&.to_i64?) || raise Hotdish::Monitoring::ValidationError.new("pick a VM")
          interval = (body["interval_seconds"]? || "60").strip.to_i? || raise Hotdish::Monitoring::ValidationError.new("the interval has to be a whole number of seconds")
          expected_text = (body["expected_status"]? || "").strip
          expected = expected_text.empty? ? nil : (expected_text.to_i? || raise Hotdish::Monitoring::ValidationError.new("the expected status has to be a number"))
          {vm_id: vm_id, kind: body["kind"]? || "", target: body["target"]? || "", expected_status: expected, interval: interval}
        end

        def self.save_rules(env : HTTP::Server::Context) : String
          body = env.params.body
          rules = Hotdish::Monitoring::Rules.all
          changes = [] of {Hotdish::Monitoring::Rule, Float64?, Int32?, Bool}
          begin
            rules.each do |rule|
              threshold_text = (body["threshold_#{rule.key}"]? || "").strip
              duration_text = (body["duration_#{rule.key}"]? || "").strip
              threshold = threshold_text.empty? ? nil : (threshold_text.to_f? || raise Hotdish::Monitoring::ValidationError.new("#{rule.name}: the threshold has to be a number"))
              duration = duration_text.empty? ? nil : (duration_text.to_i? || raise Hotdish::Monitoring::ValidationError.new("#{rule.name}: the duration has to be a whole number of seconds"))
              enabled = body.has_key?("enabled_#{rule.key}")
              changed = enabled != rule.enabled || (threshold && threshold != rule.threshold) || (duration && duration != rule.duration_seconds)
              changes << {rule, threshold, duration, enabled} if changed
            end
            changes.each { |(rule, threshold, duration, enabled)| Hotdish::Monitoring::Rules.update(rule.key, threshold, duration, enabled, actor(env)) }
            redirect_with(env, "/monitoring/rules", "success", changes.empty? ? "Nothing changed, so nothing was saved." : "Saved #{changes.size} rule#{changes.size == 1 ? "" : "s"}.")
          rescue error : Hotdish::Monitoring::ValidationError
            page_rules(env, error.message, form_values(env))
          end
        end

        def self.page_alerts(env : HTTP::Server::Context) : String
          title = "Monitoring"
          nav = "monitoring"
          requested = env.params.query["page"]?.try(&.to_i?) || 1
          total = Hotdish::Monitoring::Alerts.history_count
          pages = {((total + PAGE_SIZE - 1) // PAGE_SIZE).to_i, 1}.max
          page = requested.clamp(1, pages)
          firing = Hotdish::Monitoring::Alerts.firing
          history = Hotdish::Monitoring::Alerts.history(PAGE_SIZE, (page - 1) * PAGE_SIZE)
          rule_names = Hotdish::Monitoring::Rules.all.to_h { |rule| {rule.key, rule.name} }
          env.set "scripts", PAGE_SCRIPTS
          render "src/views/monitoring/alerts.ecr", "src/views/layout.ecr"
        end

        def self.page_rules(env : HTTP::Server::Context, error : String? = nil, form : Hash(String, String) = {} of String => String) : String
          title = "Monitoring"
          nav = "monitoring"
          rules = Hotdish::Monitoring::Rules.all
          env.set "scripts", PAGE_SCRIPTS
          render "src/views/monitoring/rules.ecr", "src/views/layout.ecr"
        end

        def self.page_channels(env : HTTP::Server::Context, error : String? = nil, form : Hash(String, String) = {} of String => String) : String
          title = "Monitoring"
          nav = "monitoring"
          channels = Hotdish::Monitoring::AlertChannels.all
          smtp_ready = Hotdish::Mailer.configured?
          env.set "scripts", PAGE_SCRIPTS
          render "src/views/monitoring/channels.ecr", "src/views/layout.ecr"
        end

        def self.vm_options : Array({Int64, String})
          Hotdish::VMs::Repo.all.map { |vm| {vm.id, vm.name} }.sort_by(&.[1])
        end

        def self.page_checks(env : HTTP::Server::Context, error : String? = nil, form : Hash(String, String) = {} of String => String) : String
          title = "Monitoring"
          nav = "monitoring"
          checks = Hotdish::Monitoring::Checks.all
          vms = vm_options
          check = nil.as(Hotdish::Monitoring::Check?)
          env.set "scripts", PAGE_SCRIPTS
          render "src/views/monitoring/checks.ecr", "src/views/layout.ecr"
        end

        def self.page_check_edit(env : HTTP::Server::Context, check : Hotdish::Monitoring::Check, error : String? = nil, form : Hash(String, String) = {} of String => String) : String
          title = "Monitoring"
          nav = "monitoring"
          vms = vm_options
          env.set "scripts", PAGE_SCRIPTS
          render "src/views/monitoring/check_edit.ecr", "src/views/layout.ecr"
        end

        def self.page_host(env : HTTP::Server::Context) : String
          title = "Monitoring"
          nav = "monitoring"
          hosts = Hotdish.db.reader.query_all("SELECT id, name, status FROM hosts ORDER BY id") { |rs| HostRow.new(rs.read(Int64), rs.read(String), rs.read(String)) }
          requested = env.params.query["host"]?.try(&.to_i64?)
          host = hosts.find { |row| row.id == requested } || hosts.first?
          requested_range = env.params.query["range"]? || "1h"
          range = Hotdish::Monitoring::RANGES.has_key?(requested_range) ? requested_range : "1h"
          stats = host.try { |row| Hotdish::Monitoring.latest_host(row.id) }
          vm_health = host ? vm_health_for(host.id) : [] of VMHealth
          env.set "scripts", CHART_SCRIPTS
          env.set "styles", CHART_STYLES
          render "src/views/monitoring/host.ecr", "src/views/layout.ecr"
        end

        def self.vm_health_for(host_id : Int64) : Array(VMHealth)
          store = Hotdish::Monitoring.store
          rows = Hotdish.db.reader.query_all("SELECT name, desired_state FROM vms WHERE host_id = ? ORDER BY name", host_id) { |rs| {rs.read(String), rs.read(String)} }
          rows.map do |(name, desired)|
            state = store.vm_state(host_id, name)
            agent = store.agent_state(host_id, name)
            tailscale = store.tailscale(name)
            VMHealth.new(
              name,
              desired,
              state ? (state.up ? "running" : "offline") : "unknown",
              agent ? (agent.responsive ? "online" : "offline") : "unknown",
              tailscale.nil? ? "unknown" : (tailscale ? "online" : "offline")
            )
          end
        end

        def self.chart_series(host_id : Int64, range : String, metrics : Array({String, String})) : String
          metrics.map do |(metric, label)|
            {url: "/api/v1/metrics?host_id=#{host_id}&subject=host&metric=#{metric}&range=#{range}", label: label, metric: metric}
          end.to_json
        end

        def self.rule_unit(rule : Hotdish::Monitoring::Rule) : String
          Hotdish::Monitoring::Rules::UNITS[rule.key]? || ""
        end

        def self.channel_target(channel : Hotdish::Monitoring::AlertChannel) : String
          if channel.email?
            channel.recipients.empty? ? "SMTP recipients from Integrations" : channel.recipients.join(", ")
          else
            URI.parse(channel.target).host || "webhook"
          end
        end
      end
    end
  end
end
