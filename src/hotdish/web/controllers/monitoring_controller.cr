require "json"
require "../presenters/monitoring_forms"
require "../controller"
require "../../monitoring/monitoring"

module Hotdish
  module Web
    module Controllers
      class MonitoringController < Controller
        def self.routes : Nil
          Amber::Server.router.draw :web do
            route :get, "/monitoring", MonitoringController, :alerts
            route :head, "/monitoring", MonitoringController, :alerts
            route :get, "/monitoring/rules", MonitoringController, :rules
            route :head, "/monitoring/rules", MonitoringController, :rules
            route :get, "/monitoring/channels", MonitoringController, :channels
            route :head, "/monitoring/channels", MonitoringController, :channels
            route :get, "/monitoring/checks", MonitoringController, :checks
            route :head, "/monitoring/checks", MonitoringController, :checks
            route :get, "/monitoring/checks/:id/edit", MonitoringController, :edit_check
            route :head, "/monitoring/checks/:id/edit", MonitoringController, :edit_check
            route :get, "/monitoring/host", MonitoringController, :host
            route :head, "/monitoring/host", MonitoringController, :host
            route :post, "/monitoring/alerts/:id/ack", MonitoringController, :acknowledge
            route :post, "/monitoring/rules", MonitoringController, :update_rules
            route :post, "/monitoring/channels", MonitoringController, :create_channel
            route :post, "/monitoring/channels/:id/test", MonitoringController, :test_channel
            route :post, "/monitoring/channels/:id/toggle", MonitoringController, :toggle_channel
            route :post, "/monitoring/channels/:id/delete", MonitoringController, :destroy_channel
            route :post, "/monitoring/checks", MonitoringController, :create_check
            route :post, "/monitoring/checks/:id/update", MonitoringController, :update_check
            route :post, "/monitoring/checks/:id/toggle", MonitoringController, :toggle_check
            route :post, "/monitoring/checks/:id/delete", MonitoringController, :destroy_check
            route :post, "/api/v1/metrics/push", MonitoringController, :push_metrics
            route :get, "/monitoring/custom/points/:id", MonitoringController, :custom_points
            route :head, "/monitoring/custom/points/:id", MonitoringController, :custom_points
            route :get, "/monitoring/custom/:kind/:id", MonitoringController, :custom
            route :head, "/monitoring/custom/:kind/:id", MonitoringController, :custom
            route :get, "/monitoring/custom/:kind/:id/data", MonitoringController, :custom_data
            route :head, "/monitoring/custom/:kind/:id/data", MonitoringController, :custom_data
            route :post, "/monitoring/custom/:kind/:id/:operation", MonitoringController, :configure
            route :get, "/api/v1/metrics", MonitoringController, :metrics
            route :head, "/api/v1/metrics", MonitoringController, :metrics
            route :get, "/api/v1/alerts", MonitoringController, :api_alerts
            route :head, "/api/v1/alerts", MonitoringController, :api_alerts
            route :post, "/api/v1/alerts/:id/ack", MonitoringController, :api_acknowledge
            route :get, "/api/v1/host/:id/stats", MonitoringController, :host_stats
            route :head, "/api/v1/host/:id/stats", MonitoringController, :host_stats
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
          rule_names["custom_metric"] = "Custom metric"
          context.page.scripts = PAGE_SCRIPTS
          application_layout = Presenters::ApplicationLayout.load(context)
          render "monitoring/alerts.ecr"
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
          check = request.matched_route.params["id"].to_i64?.try { |id| Hotdish::Monitoring::Checks.find(id) }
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
          id = request.matched_route.params["id"].to_i64?
          if id && Hotdish::Monitoring::Alerts.acknowledge(id, actor(context))
            redirect_with(context, "/monitoring", "success", "Alert acknowledged.")
          else
            redirect_with(context, "/monitoring", "error", "That alert already cleared, or it doesn't exist.")
          end
        end

        def update_rules : String
          body = RequestData.form(context)
          rules = Hotdish::Monitoring::Rules.all
          changes = [] of Hotdish::Monitoring::Rule
          begin
            rules.each do |rule|
              threshold_text = (body["threshold_#{rule.key}"]? || "").strip
              duration_text = (body["duration_#{rule.key}"]? || "").strip
              threshold = threshold_text.empty? ? nil : (threshold_text.to_f? || raise Hotdish::Monitoring::ValidationError.new("#{rule.name}: the threshold has to be a number"))
              duration = duration_text.empty? ? nil : (duration_text.to_i? || raise Hotdish::Monitoring::ValidationError.new("#{rule.name}: the duration has to be a whole number of seconds"))
              enabled = body.has_key?("enabled_#{rule.key}")
              changed = enabled != rule.enabled || (threshold && threshold != rule.threshold) || (duration && duration != rule.duration_seconds)
              changes << Hotdish::Monitoring::Rules.checked(rule.key, threshold, duration, enabled) if changed
            end
            Hotdish::Monitoring::Rules.save(changes, actor(context))
            redirect_with(context, "/monitoring/rules", "success", changes.empty? ? "Nothing changed, so nothing was saved." : "Saved #{changes.size} rule#{changes.size == 1 ? "" : "s"}.")
          rescue error : Hotdish::Monitoring::ValidationError
            page_rules(error.message, form_values)
          end
        end

        def create_channel : String?
          body = RequestData.form(context)
          begin
            channel = Hotdish::Monitoring::AlertChannels.create(body["name"]? || "", body["type"]? || "", body["target"]? || "", actor(context))
            redirect_with(context, "/monitoring/channels", "success", "Added the #{channel.name} channel.")
          rescue error : Hotdish::Monitoring::ValidationError
            page_channels(error.message, form_values)
          end
        end

        def test_channel : String?
          id = request.matched_route.params["id"].to_i64? || 0_i64
          begin
            response = Hotdish::Monitoring::AlertChannels.test(id, actor(context))
            redirect_with(context, "/monitoring/channels", "success", "Sent a test message. #{response.byte_slice(0, 200)}")
          rescue error : Hotdish::Monitoring::Error | Hotdish::Mailer::Error
            redirect_with(context, "/monitoring/channels", "error", "The test failed. #{(error.message || "").byte_slice(0, 300)}")
          end
        end

        def toggle_channel : String?
          id = request.matched_route.params["id"].to_i64? || 0_i64
          channel = Hotdish::Monitoring::AlertChannels.find(id)
          if channel
            Hotdish::Monitoring::AlertChannels.set_enabled(id, !channel.enabled, actor(context))
            redirect_with(context, "/monitoring/channels", "success", "#{channel.enabled ? "Paused" : "Resumed"} #{channel.name}.")
          else
            redirect_with(context, "/monitoring/channels", "error", "No channel with that ID.")
          end
        end

        def destroy_channel : String?
          id = request.matched_route.params["id"].to_i64? || 0_i64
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
          id = request.matched_route.params["id"].to_i64? || 0_i64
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
          id = request.matched_route.params["id"].to_i64? || 0_i64
          check = Hotdish::Monitoring::Checks.find(id)
          if check
            Hotdish::Monitoring::Checks.set_enabled(id, !check.enabled, actor(context))
            redirect_with(context, "/monitoring/checks", "success", "#{check.enabled ? "Paused" : "Resumed"} the check on #{check.vm_name}.")
          else
            redirect_with(context, "/monitoring/checks", "error", "No check with that ID.")
          end
        end

        def destroy_check : String?
          id = request.matched_route.params["id"].to_i64? || 0_i64
          if Hotdish::Monitoring::Checks.delete(id, actor(context))
            redirect_with(context, "/monitoring/checks", "success", "Removed the check.")
          else
            redirect_with(context, "/monitoring/checks", "error", "No check with that ID.")
          end
        end

        alias Custom = Hotdish::Monitoring::Custom

        def push_metrics : String
          key = context.reporting_key
          return json_error(401, "Use a reporting key.") unless key
          result = report(key)
          context.response.status_code = result.status
          context.response.content_type = "application/json"
          result.status == 202 ? {message: result.message}.to_json : {error: result.message}.to_json
        end

        private def report(key : Custom::Key) : Custom::Result
          unless Amber::Router::Params.media_type?(request.headers["Content-Type"]?, "application/json")
            return Custom.reject(key, 415, "Send application/json.")
          end
          if (request.content_length || 0) > key.kib * 1024
            return Custom.reject(key, 413, "Report exceeds the size limit.")
          end
          fields = RequestData.json(context)
          Custom.ingest(key, fields, context.json_bytes)
        rescue RequestData::PayloadTooLarge
          Custom.reject(key, 413, "Report exceeds the size limit.")
        rescue RequestData::BadRequest
          Custom.reject(key, 400, "Send valid JSON.")
        end

        private def custom_source : String
          params = request.matched_route.params
          "#{params["kind"]}/#{params["id"]}"
        end

        def custom : String
          source = custom_source
          machine = Custom.machine(source)
          return Pages.not_found(context, "monitoring", "Machine not found", "Choose a VM or host.", "/monitoring/custom/fleet/0", "Custom metrics") unless machine
          title = "Custom metrics"
          nav = "monitoring"
          context.page.custom_metrics(source, "custom")
          application_layout = Presenters::ApplicationLayout.load(context)
          render "monitoring/custom.ecr"
        end

        def custom_data : String
          source = custom_source
          return json_error(404, "Unknown machine.") unless Custom.machine(source)
          context.response.content_type = "application/json"
          Custom.data(source, source == Custom::FLEET && request.query_params.has_key?("dashboard"))
        end

        def custom_points : String
          query = request.query_params
          period, error = Hotdish::Monitoring::Period.resolve(query["range"]?, query["from"]?, query["to"]?, Hotdish::Monitoring.now_unix)
          return json_error(400, error) if error
          id = request.matched_route.params["id"].to_i64? || 0_i64
          series = Custom.series(id, period, query["agg"]? || "auto")
          return json_error(404, "Metric not found.") unless series
          context.response.content_type = "application/json"
          {points: series.points, step: series.step, from: series.from, to: series.to}.to_json
        rescue error : Hotdish::Monitoring::ValidationError
          json_error(422, error.message.to_s)
        end

        def configure : String
          source = custom_source
          return json_error(404, "Unknown machine.") unless Custom.machine(source)
          input = RequestData.json(context)
          action = request.matched_route.params["operation"]
          context.response.content_type = "application/json"
          if action == "key"
            secret = Custom.issue(source, input["name"]?.try(&.as_s?).to_s, actor(context))
            return {secret: secret}.to_json
          end
          Custom.change(source, action, input, actor(context))
          {ok: true}.to_json
        rescue error : Hotdish::Monitoring::ValidationError
          json_error(422, error.message.to_s)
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
          id = request.matched_route.params["id"].to_i64?
          return json_error(404, "no alert with that ID") unless id
          return json_error(404, "no alert with that ID") unless Hotdish::Monitoring::Alerts.find(id)
          return json_error(409, "that alert isn't firing") unless Hotdish::Monitoring::Alerts.acknowledge(id, actor(context))
          context.response.content_type = "application/json"
          {ok: true, alert: Hotdish::Monitoring::Alerts.find(id)}.to_json
        end

        def host_stats : String?
          id = request.matched_route.params["id"].to_i64?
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
          RequestData.form(context).each { |key, value| values[key] = value unless key == "_csrf" }
          values
        end

        private def check_input : NamedTuple(vm_id: Int64, kind: String, target: String, expected_status: Int32?, interval: Int32)
          body = RequestData.form(context)
          vm_id = body["vm_id"]?.try(&.to_i64?) || raise Hotdish::Monitoring::ValidationError.new("pick a VM")
          interval = (body["interval_seconds"]? || "60").strip.to_i? || raise Hotdish::Monitoring::ValidationError.new("the interval has to be a whole number of seconds")
          expected_text = (body["expected_status"]? || "").strip
          expected = expected_text.empty? ? nil : (expected_text.to_i? || raise Hotdish::Monitoring::ValidationError.new("the expected status has to be a number"))
          {vm_id: vm_id, kind: body["kind"]? || "", target: body["target"]? || "", expected_status: expected, interval: interval}
        end

        private def page_rules(error : String? = nil, form : Hash(String, String) = {} of String => String) : String
          title = "Monitoring"
          nav = "monitoring"
          rules = Hotdish::Monitoring::Rules.all.map { |rule| Presenters::MonitoringRule.build(rule, form) }
          context.page.scripts = PAGE_SCRIPTS
          application_layout = Presenters::ApplicationLayout.load(context)
          render "monitoring/rules.ecr"
        end

        private def page_channels(error : String? = nil, form : Hash(String, String) = {} of String => String) : String
          title = "Monitoring"
          nav = "monitoring"
          channels = Hotdish::Monitoring::AlertChannels.all.map { |channel| Presenters::MonitoringChannel.build(channel) }
          renotify = Settings.int("alerts.renotify_hours")
          smtp_ready = Hotdish::Mailer.configured?
          context.page.scripts = PAGE_SCRIPTS
          application_layout = Presenters::ApplicationLayout.load(context)
          render "monitoring/channels.ecr"
        end

        private def vm_options : Array({Int64, String})
          Hotdish::VMs::Repo.all.map { |vm| {vm.id, vm.name} }.sort_by(&.[1])
        end

        private def page_checks(error : String? = nil, form : Hash(String, String) = {} of String => String) : String
          title = "Monitoring"
          nav = "monitoring"
          checks = Hotdish::Monitoring::Checks.all
          vms = vm_options
          check_form = Presenters::MonitoringCheckForm.build(form)
          context.page.scripts = PAGE_SCRIPTS
          application_layout = Presenters::ApplicationLayout.load(context)
          render "monitoring/checks.ecr"
        end

        private def page_check_edit(check : Hotdish::Monitoring::Check, error : String? = nil, form : Hash(String, String) = {} of String => String) : String
          title = "Monitoring"
          nav = "monitoring"
          vms = vm_options
          check_form = Presenters::MonitoringCheckForm.build(form, check)
          context.page.scripts = PAGE_SCRIPTS
          application_layout = Presenters::ApplicationLayout.load(context)
          render "monitoring/check_edit.ecr"
        end
      end
    end
  end
end
