require "./host_resource_controller"
require "json"
require "../helpers"
require "../error_pages"
require "../auth_handler"
require "../../remote/enrollment"
require "../../remote/controller"
require "../../host_hardening"
require "../../remote/installer"
require "../../remote/move"
require "../../remote/panel_move"
require "../../remote/join"
require "../params"
require "../presenters/vm_presenter"
require "../api"
require "../pages"
require "../presenters/host_presenter"
require "../presenters/host_health_page"
require "../presenters/dashboard_presenter"
require "../../vms/ip_pool"
require "../../vms/intake"
require "../../vms/host_defaults"
require "../../realtime/host_shell"

require "../controller"

module Hotdish
  module Web
    module Controllers
      class HostsController < HostResourceController
        def self.routes : Nil
          Amber::Server.router.draw :web do
            route :get, "/hosts", HostsController, :index
            route :head, "/hosts", HostsController, :index
            route :post, "/hosts", HostsController, :create
            route :post, "/hosts/:id/health/check", HostsController, :health_check
            route :post, "/hosts/:id/health/schedule", HostsController, :health_schedule
            route :get, "/api/v1/hosts/:id/health", HostsController, :api_health
            route :head, "/api/v1/hosts/:id/health", HostsController, :api_health
            route :post, "/api/v1/hosts/:id/health/check", HostsController, :api_health_check
            route :post, "/hosts/:id/remove", HostsController, :remove
            route :get, "/api/v1/hosts", HostsController, :api_index
            route :head, "/api/v1/hosts", HostsController, :api_index
          end
        end

        def self.page_routes : Nil
          Amber::Server.router.draw :web do
            route :get, "/hosts/:id", HostsController, :show
            route :head, "/hosts/:id", HostsController, :show
            route :get, "/hosts/:id/:tab", HostsController, :show
            route :head, "/hosts/:id/:tab", HostsController, :show
            route :get, "/hosts/:id/:tab/fresh", HostsController, :fresh_tab
            route :head, "/hosts/:id/:tab/fresh", HostsController, :fresh_tab
          end
        end

        def api_index : String
          context.response.content_type = "application/json"
          {hosts: Presenters::HostInventory.rows.map(&.to_json_hash)}.to_json
        end

        def health_check : String
          row = find() || return redirect_with(context, "/hosts", "error", "That host doesn't exist.")
          report = Monitoring::HostHealth.check(row.id, actor(context))
          kind = report.status == "passed" ? "success" : (report.status == "failed" ? "danger" : "warning")
          redirect_with(context, Presenters::HostPresenter.path(row.id, "health"), kind, "Saved the health check for #{row.name} (#{report.status}).")
        end

        def health_schedule : String
          row = find() || return redirect_with(context, "/hosts", "error", "That host doesn't exist.")
          path = Presenters::HostPresenter.path(row.id, "health")
          interval = RequestData.form(context)["interval_seconds"]?.try(&.to_i?) || -1
          begin
            Monitoring::HostHealth.configure(row.id, interval, actor(context))
            redirect_with(context, path, "success", interval.zero? ? "Routine checks are off for #{row.name}." : "Saved the routine check schedule for #{row.name}.")
          rescue error : Monitoring::ValidationError
            redirect_with(context, path, "error", error.message.to_s)
          end
        end

        def api_health : String
          Api.call(context) do
            row = find_api() || raise Hotdish::VMs::NotFoundError.new("that host doesn't exist")
            context.response.headers["Cache-Control"] = "no-store"
            Monitoring::HostHealth.current(row.id).to_json
          end
        end

        def api_health_check : String
          Api.call(context) do
            row = find_api() || raise Hotdish::VMs::NotFoundError.new("that host doesn't exist")
            Monitoring::HostHealth.check(row.id, actor(context)).to_json
          end
        end

        def panel_url : String
          configured = Settings.get("agent.public_url").to_s.strip
          return configured unless configured.empty?
          host = Remote.dial_host(context.request.headers["Host"]? || "panel").presence || "panel"
          _, port = Remote.split_address(Remote.listen_address)
          "https://#{host}:#{port}"
        end

        def show(error : String? = nil) : String
          row = find()
          return Pages.not_found(context, "hosts", "Host not found", "That host doesn't exist.", "/hosts", "Back to hosts") unless row
          tab = request.matched_route.params["tab"]?
          if target = Presenters::HostPresenter.redirect_for(row.id, tab, context.request.query_params)
            Web.redirect(context, target, 301)
            return ""
          end
          if tab && !Presenters::HostPresenter.page_keys.includes?(tab)
            return Pages.not_found(context, "hosts", "Page not found", "#{row.name} doesn't have that page.", Presenters::HostPresenter.path(row.id), "Back to #{row.name}")
          end
          host_page(row, error)
        end

        def fresh_tab : String
          tab = request.matched_route.params["tab"]? || ""
          context.response.headers["Cache-Control"] = "no-store"
          if tab == "health" && (id = request.matched_route.params["id"].to_i64?) && Hosts::Repo.name?(id)
            report = Monitoring::HostHealth.current(id)
            context.response.headers["X-Health-Last"] = Monitoring::HostHealth.last_id(id).to_s
            if due = Monitoring::HostHealth.schedule(id).next_at
              context.response.headers["X-Health-Next"] = Time.unix(due).to_local.to_s("%b %-d, %H:%M")
            end
            return render "hosts/health_current.ecr", layout: false
          end
          row = find()
          unless row && Presenters::HostPresenter::LIVE_TABS.includes?(tab)
            context.response.status_code = 404
            return ""
          end
          page = Presenters::HostPresenter.page(row, tab, "", fresh: true)
          details = Presenters::HostDetails.new(page)
          render "hosts/fresh.ecr", layout: false
        end

        def host_page(row : Row, error : String? = nil) : String
          page = Presenters::HostPresenter.page(row, request.matched_route.params["tab"]? || "overview", request.query_params["range"]? || "", request.query_params["month"]?, request.query_params["from"]?, request.query_params["to"]?)
          page.error = error
          title = row.name
          nav = "hosts"
          panel_s3 = !Settings.string("s3.bucket").empty?
          min_version = Remote::MIN_AGENT_VERSION
          shell_offered = !row.local? || Realtime::HostShell.supported?(Hotdish::Hosts.get?(row.id))
          health_page = nil
          case page.tab
          when "health"
            context.response.headers["Cache-Control"] = "no-store"
            health_page = Presenters::HostHealthPage.new(row.id, request.query_params)
            context.page.scripts = "vendor/uplot/uPlot.iife.min.js js/charts.js js/monitoring.js"
            context.page.styles = "vendor/uplot/uPlot.min.css"
          when "overview"
            context.page.scripts = "js/dashboard.js"
          when "charts"
            context.page.scripts = "vendor/uplot/uPlot.iife.min.js js/charts.js js/monitoring.js"
            context.page.styles = "vendor/uplot/uPlot.min.css"
          when "storage"
            context.page.scripts = "js/hosts.js"
          when "security", "updates"
            context.page.scripts = "js/system.js js/hosts.js"
          when "settings"
            context.page.scripts = "js/system.js"
          when "isos"
            context.page.scripts = "js/isos.js"
          end
          context.page.custom_metrics("host/#{row.id}", page.tab)
          details = Presenters::HostDetails.new(page)
          chart_controls = Presenters::ChartControls.build(page.range, page.charts, page.bandwidth)
          recent_rows = Presenters::JobRow.build_all(page.jobs, page.job_paths, page.job_places)
          application_layout = Presenters::ApplicationLayout.load(context)
          render "hosts/show.ecr"
        end

        def index(error : String? = nil, name : String = "", new_token : String? = nil, new_name : String? = nil) : String
          title = "Hosts"
          nav = "hosts"
          hosts = Presenters::HostInventory.rows
          installs = Remote::Installer::Pending.all
          joins = Remote::Join.pending
          command = new_token ? "hotdish agent enroll #{new_token} --panel #{panel_url()}" : nil
          min_version = Remote::MIN_AGENT_VERSION
          s3_global = !Settings.string("s3.bucket").empty?
          context.page.scripts = "js/system.js"
          list = Presenters::HostList.new(hosts, joins)
          application_layout = Presenters::ApplicationLayout.load(context)
          render "hosts/index.ecr"
        end

        def create : String?
          name = (RequestData.form(context)["name"]? || "").strip
          begin
            token = Remote::Enrollment.create_token(name, actor(context))
            index(nil, "", token, name)
          rescue error : Remote::EnrollmentError
            context.response.status_code = 422
            index(error.message, name)
          end
        end

        def remove : String?
          row = find()
          return redirect_with(context, "/hosts", "error", "That host doesn't exist.") unless row
          if message = Presenters::HostInventory.removal_error(row, (RequestData.form(context)["confirm"]? || "").strip)
            return redirect_with(context, "/hosts", "error", message)
          end
          Hotdish::Hosts::Removal.delete(row.id)
          Hotdish::Audit.record("host.remove", actor(context), target: "host:#{row.name}")
          redirect_with(context, "/hosts", "success", "Removed #{row.name}. Its agent can't connect to the panel any more.")
        end
      end
    end
  end
end
