require "json"
require "../controller"
require "../../monitoring/monitoring"

module Hotdish
  module Web
    module Controllers
      class MonitoringController < Controller
        def self.routes : Nil
          get "/monitoring" do |env|
            MonitoringController.new(env).alerts
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/monitoring/rules" do |env|
            MonitoringController.new(env).rules
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/monitoring/channels" do |env|
            MonitoringController.new(env).channels
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/monitoring/checks" do |env|
            MonitoringController.new(env).checks
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/monitoring/checks/:id/edit" do |env|
            MonitoringController.new(env).edit_check
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/monitoring/host" do |env|
            MonitoringController.new(env).host
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/monitoring/alerts/:id/ack" do |env|
            MonitoringController.new(env).acknowledge
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/monitoring/rules" do |env|
            MonitoringController.new(env).update_rules
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/monitoring/channels" do |env|
            MonitoringController.new(env).create_channel
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/monitoring/channels/:id/test" do |env|
            MonitoringController.new(env).test_channel
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/monitoring/channels/:id/toggle" do |env|
            MonitoringController.new(env).toggle_channel
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/monitoring/channels/:id/delete" do |env|
            MonitoringController.new(env).destroy_channel
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/monitoring/checks" do |env|
            MonitoringController.new(env).create_check
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/monitoring/checks/:id/update" do |env|
            MonitoringController.new(env).update_check
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/monitoring/checks/:id/toggle" do |env|
            MonitoringController.new(env).toggle_check
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/monitoring/checks/:id/delete" do |env|
            MonitoringController.new(env).destroy_check
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/api/v1/metrics" do |env|
            MonitoringController.new(env).metrics
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/api/v1/alerts" do |env|
            MonitoringController.new(env).api_alerts
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/alerts/:id/ack" do |env|
            MonitoringController.new(env).api_acknowledge
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/api/v1/host/:id/stats" do |env|
            MonitoringController.new(env).host_stats
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
        end

        def alerts : String
          title = "Monitoring"
          nav = "monitoring"
          requested = request.query_params["page"]?.try(&.to_i?) || 1
          total = Hotdish::Monitoring::Alerts.history_count
          pages = {((total + PAGE_SIZE - 1) // PAGE_SIZE).to_i, 1}.max
          page = requested.clamp(1, pages)
          firing = Hotdish::Monitoring::Alerts.firing
          history = Hotdish::Monitoring::Alerts.history(PAGE_SIZE, (page - 1) * PAGE_SIZE)
          rule_names = Hotdish::Monitoring::Rules.all.to_h { |rule| {rule.key, rule.name} }
          context.set "scripts", PAGE_SCRIPTS
          env = context
          render "src/views/monitoring/alerts.ecr", "src/views/layout.ecr"
        end

        def rules : String?
          page_rules
        end

        def channels : String?
          page_channels
        end

        def checks : String?
          page_checks
        end

        def edit_check : String?
          check = context.params.url["id"].to_i64?.try { |id| Hotdish::Monitoring::Checks.find(id) }
          return redirect_with(context, "/monitoring/checks", "error", "No check with that ID.") unless check
          page_check_edit(check)
        end

        def host : String?
          requested = request.query_params["host"]?.try(&.to_i64?)
          host_id = requested || Hotdish.db.reader.query_one?("SELECT id FROM hosts ORDER BY id LIMIT 1", as: Int64) || 1_i64
          forwarded = {} of String => String
          {"range", "from", "to"}.each { |key| request.query_params[key]?.try { |value| forwarded[key] = value } }
          Web.redirect(context, forwarded.empty? ? "/hosts/#{host_id}/charts" : "/hosts/#{host_id}/charts?#{HTTP::Params.encode(forwarded)}")
          ""
        end

        def acknowledge : String?
          id = context.params.url["id"].to_i64?
          if id && Hotdish::Monitoring::Alerts.acknowledge(id, actor(context))
            redirect_with(context, "/monitoring", "success", "Alert acknowledged.")
          else
            redirect_with(context, "/monitoring", "error", "That alert already cleared, or it doesn't exist.")
          end
        end

        def update_rules : String
          body = context.params.body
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
            changes.each { |(rule, threshold, duration, enabled)| Hotdish::Monitoring::Rules.update(rule.key, threshold, duration, enabled, actor(context)) }
            redirect_with(context, "/monitoring/rules", "success", changes.empty? ? "Nothing changed, so nothing was saved." : "Saved #{changes.size} rule#{changes.size == 1 ? "" : "s"}.")
          rescue error : Hotdish::Monitoring::ValidationError
            page_rules(error.message, form_values)
          end
        end

        def create_channel : String?
          body = context.params.body
          begin
            channel = Hotdish::Monitoring::AlertChannels.create(body["name"]? || "", body["type"]? || "", body["target"]? || "", actor(context))
            redirect_with(context, "/monitoring/channels", "success", "Added the #{channel.name} channel.")
          rescue error : Hotdish::Monitoring::ValidationError
            page_channels(error.message, form_values)
          end
        end

        def test_channel : String?
          id = context.params.url["id"].to_i64? || 0_i64
          begin
            response = Hotdish::Monitoring::AlertChannels.test(id, actor(context))
            redirect_with(context, "/monitoring/channels", "success", "Sent a test message. #{response.byte_slice(0, 200)}")
          rescue error : Hotdish::Monitoring::Error | Hotdish::Mailer::Error
            redirect_with(context, "/monitoring/channels", "error", "The test failed. #{(error.message || "").byte_slice(0, 300)}")
          end
        end

        def toggle_channel : String?
          id = context.params.url["id"].to_i64? || 0_i64
          channel = Hotdish::Monitoring::AlertChannels.find(id)
          if channel
            Hotdish::Monitoring::AlertChannels.set_enabled(id, !channel.enabled, actor(context))
            redirect_with(context, "/monitoring/channels", "success", "#{channel.enabled ? "Paused" : "Resumed"} #{channel.name}.")
          else
            redirect_with(context, "/monitoring/channels", "error", "No channel with that ID.")
          end
        end

        def destroy_channel : String?
          id = context.params.url["id"].to_i64? || 0_i64
          if Hotdish::Monitoring::AlertChannels.delete(id, actor(context))
            redirect_with(context, "/monitoring/channels", "success", "Removed the channel.")
          else
            redirect_with(context, "/monitoring/channels", "error", "No channel with that ID.")
          end
        end

        def create_check : String?
          begin
            input = check_input
            check = Hotdish::Monitoring::Checks.create(input[:vm_id], input[:kind], input[:target], input[:expected_status], input[:interval], actor(context))
            redirect_with(context, "/monitoring/checks", "success", "Added a check on #{check.vm_name} (#{check.kind.upcase}).")
          rescue error : Hotdish::Monitoring::ValidationError
            page_checks(error.message, form_values)
          end
        end

        def update_check : String?
          id = context.params.url["id"].to_i64? || 0_i64
          existing = Hotdish::Monitoring::Checks.find(id)
          return redirect_with(context, "/monitoring/checks", "error", "No check with that ID.") unless existing
          begin
            input = check_input
            Hotdish::Monitoring::Checks.update(id, input[:vm_id], input[:kind], input[:target], input[:expected_status], input[:interval], actor(context))
            redirect_with(context, "/monitoring/checks", "success", "Saved the check.")
          rescue error : Hotdish::Monitoring::ValidationError
            page_check_edit(existing, error.message, form_values)
          end
        end

        def toggle_check : String?
          id = context.params.url["id"].to_i64? || 0_i64
          check = Hotdish::Monitoring::Checks.find(id)
          if check
            Hotdish::Monitoring::Checks.set_enabled(id, !check.enabled, actor(context))
            redirect_with(context, "/monitoring/checks", "success", "#{check.enabled ? "Paused" : "Resumed"} the check on #{check.vm_name}.")
          else
            redirect_with(context, "/monitoring/checks", "error", "No check with that ID.")
          end
        end

        def destroy_check : String?
          id = context.params.url["id"].to_i64? || 0_i64
          if Hotdish::Monitoring::Checks.delete(id, actor(context))
            redirect_with(context, "/monitoring/checks", "success", "Removed the check.")
          else
            redirect_with(context, "/monitoring/checks", "error", "No check with that ID.")
          end
        end

        def metrics : String?
          query = request.query_params
          subject = query["subject"]? || "host"
          metric = query["metric"]? || ""
          now = Hotdish::Monitoring.now_unix
          period = if query.has_key?("from") || query.has_key?("to")
                     Hotdish::Monitoring::Period.custom(query["from"]?, query["to"]?, now)
                   elsif Hotdish::Monitoring::Period.preset?(query["range"]? || Hotdish::Monitoring::Period::DEFAULT)
                     Hotdish::Monitoring::Period.preset(query["range"]? || Hotdish::Monitoring::Period::DEFAULT, now)
                   else
                     "range must be #{Hotdish::Monitoring::Period.range_list}"
                   end
          host_id = query["host_id"]?.try(&.to_i64?)
          if subject != "host" && !subject.matches?(SUBJECT_FORMAT)
            return json_error(400, "subject must be host or vm:<name>")
          end
          known = subject == "host" ? Hotdish::Monitoring::Store.host_metric?(metric) : Hotdish::Monitoring::Store::VM_METRICS.includes?(metric)
          return json_error(400, "unknown metric") unless known
          return json_error(400, period) if period.is_a?(String)
          if subject != "host"
            vm_host = Hotdish.db.reader.query_one?("SELECT host_id FROM vms WHERE name = ?", subject.lchop("vm:"), as: Int64)
            return json_error(404, "no VM with that name") unless vm_host
            host_id ||= vm_host
          end
          return json_error(400, "host_id is required") unless host_id
          context.response.content_type = "application/json"
          series = Hotdish::Monitoring.series(host_id, subject, metric, period, now)
          {points: series.points, step: series.step, source: series.source, from: series.from, to: series.to}.to_json
        end

        def api_alerts : String?
          query = request.query_params
          limit = (query["limit"]?.try(&.to_i?) || 50).clamp(1, 500)
          offset = {query["offset"]?.try(&.to_i?) || 0, 0}.max
          alerts = case query["status"]? || "firing"
                   when "firing"   then Hotdish::Monitoring::Alerts.firing
                   when "resolved" then Hotdish::Monitoring::Alerts.history(limit, offset)
                   when "all"      then Hotdish::Monitoring::Alerts.firing + Hotdish::Monitoring::Alerts.history(limit, offset)
                   else                 nil
                   end
          return json_error(400, "status must be firing, resolved or all") unless alerts
          context.response.content_type = "application/json"
          {alerts: alerts}.to_json
        end

        def api_acknowledge : String?
          id = context.params.url["id"].to_i64?
          return json_error(404, "no alert with that ID") unless id
          return json_error(404, "no alert with that ID") unless Hotdish::Monitoring::Alerts.find(id)
          return json_error(409, "that alert isn't firing") unless Hotdish::Monitoring::Alerts.acknowledge(id, actor(context))
          context.response.content_type = "application/json"
          {ok: true, alert: Hotdish::Monitoring::Alerts.find(id)}.to_json
        end

        def host_stats : String?
          id = context.params.url["id"].to_i64?
          stats = id.try { |value| Hotdish::Monitoring.latest_host(value) }
          return json_error(404, "that host hasn't reported any samples yet") unless stats
          context.response.content_type = "application/json"
          stats.to_json
        end

        PAGE_SIZE      = 25
        PAGE_SCRIPTS   = "js/monitoring.js"
        SUBJECT_FORMAT = /\Avm:[A-Za-z0-9][A-Za-z0-9_.-]*\z/

        private def json_error(status : Int32, message : String) : String
          context.response.status_code = status
          context.response.content_type = "application/json"
          {error: message}.to_json
        end

        private def form_values : Hash(String, String)
          values = {} of String => String
          context.params.body.each { |key, value| values[key] = value unless key == "_csrf" }
          values
        end

        private def check_input : NamedTuple(vm_id: Int64, kind: String, target: String, expected_status: Int32?, interval: Int32)
          body = context.params.body
          vm_id = body["vm_id"]?.try(&.to_i64?) || raise Hotdish::Monitoring::ValidationError.new("pick a VM")
          interval = (body["interval_seconds"]? || "60").strip.to_i? || raise Hotdish::Monitoring::ValidationError.new("the interval has to be a whole number of seconds")
          expected_text = (body["expected_status"]? || "").strip
          expected = expected_text.empty? ? nil : (expected_text.to_i? || raise Hotdish::Monitoring::ValidationError.new("the expected status has to be a number"))
          {vm_id: vm_id, kind: body["kind"]? || "", target: body["target"]? || "", expected_status: expected, interval: interval}
        end

        private def page_rules(error : String? = nil, form : Hash(String, String) = {} of String => String) : String
          title = "Monitoring"
          nav = "monitoring"
          rules = Hotdish::Monitoring::Rules.all
          context.set "scripts", PAGE_SCRIPTS
          env = context
          render "src/views/monitoring/rules.ecr", "src/views/layout.ecr"
        end

        private def page_channels(error : String? = nil, form : Hash(String, String) = {} of String => String) : String
          title = "Monitoring"
          nav = "monitoring"
          channels = Hotdish::Monitoring::AlertChannels.all
          smtp_ready = Hotdish::Mailer.configured?
          context.set "scripts", PAGE_SCRIPTS
          env = context
          render "src/views/monitoring/channels.ecr", "src/views/layout.ecr"
        end

        private def vm_options : Array({Int64, String})
          Hotdish::VMs::Repo.all.map { |vm| {vm.id, vm.name} }.sort_by(&.[1])
        end

        private def page_checks(error : String? = nil, form : Hash(String, String) = {} of String => String) : String
          title = "Monitoring"
          nav = "monitoring"
          checks = Hotdish::Monitoring::Checks.all
          vms = vm_options
          check = nil.as(Hotdish::Monitoring::Check?)
          context.set "scripts", PAGE_SCRIPTS
          env = context
          render "src/views/monitoring/checks.ecr", "src/views/layout.ecr"
        end

        private def page_check_edit(check : Hotdish::Monitoring::Check, error : String? = nil, form : Hash(String, String) = {} of String => String) : String
          title = "Monitoring"
          nav = "monitoring"
          vms = vm_options
          context.set "scripts", PAGE_SCRIPTS
          env = context
          render "src/views/monitoring/check_edit.ecr", "src/views/layout.ecr"
        end

        private def rule_unit(rule : Hotdish::Monitoring::Rule) : String
          Hotdish::Monitoring::Rules::UNITS[rule.key]? || ""
        end

        private def channel_target(channel : Hotdish::Monitoring::AlertChannel) : String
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
