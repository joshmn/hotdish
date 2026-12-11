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
require "../presenters/dashboard_presenter"
require "../../vms/ip_pool"
require "../../vms/intake"
require "../../vms/host_defaults"
require "../../realtime/host_shell"

require "../controller"

module Hotdish
  module Web
    module Controllers
      class HostsController < Controller
        alias Row = Presenters::HostInventory::Row

        def self.routes : Nil
          Amber::Server.router.draw :web do
            route :get, "/hosts", HostsController, :index
            route :head, "/hosts", HostsController, :index
            route :post, "/hosts", HostsController, :create
            route :get, "/hosts/new", HostsController, :new_server
            route :head, "/hosts/new", HostsController, :new_server
            route :get, "/hosts/move", HostsController, :move_page
            route :head, "/hosts/move", HostsController, :move_page
            route :post, "/hosts/move", HostsController, :move
            route :get, "/hosts/:id/panel-move", HostsController, :panel_move_page
            route :head, "/hosts/:id/panel-move", HostsController, :panel_move_page
            route :post, "/hosts/:id/panel-move", HostsController, :start_panel_move
            route :post, "/hosts/install", HostsController, :install_server
            route :post, "/hosts/join", HostsController, :create_join
            route :get, "/hosts/joins/:id", HostsController, :join_state
            route :head, "/hosts/joins/:id", HostsController, :join_state
            route :post, "/hosts/joins/:id/cancel", HostsController, :cancel_join
            route :post, "/api/v1/hosts/join", HostsController, :api_join
            route :post, "/hosts/installs/:id/retry", HostsController, :retry_install
            route :post, "/hosts/installs/:id/remove", HostsController, :remove_install
            route :post, "/hosts/:id/ips", HostsController, :add_ips
            route :post, "/hosts/:id/ips/:address_id/remove", HostsController, :remove_ip
            route :post, "/hosts/:id/remove", HostsController, :remove
            route :post, "/hosts/:id/s3", HostsController, :save_s3
            route :post, "/hosts/:id/upgrade", HostsController, :upgrade
            route :post, "/hosts/:id/tailscale-ssh", HostsController, :tailscale_ssh
            route :post, "/hosts/:id/vm-firewalls", HostsController, :vm_firewalls
            route :post, "/hosts/:id/harden", HostsController, :harden_now
            route :post, "/hosts/:id/harden/undo", HostsController, :undo_hardening
            route :post, "/hosts/:id/hardening-choices", HostsController, :save_choices
            route :post, "/hosts/:id/new-vms", HostsController, :save_new_vms
            route :post, "/hosts/:id/vm-defaults", HostsController, :save_vm_defaults
            route :get, "/api/v1/hosts", HostsController, :api_index
            route :head, "/api/v1/hosts", HostsController, :api_index
            route :patch, "/api/v1/hosts/:id", HostsController, :api_update
            route :post, "/api/v1/hosts/:id/ips", HostsController, :api_add_ips
            route :post, "/api/v1/hosts/:id/ips/:address_id/remove", HostsController, :api_remove_ip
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

        def cancel_join : String
          id = request.matched_route.params["id"].to_i64?
          row = id ? Remote::Join.cancel(id, actor(context)) : nil
          return redirect_with(context, "/hosts", "error", "That join command is already gone.") unless row
          redirect_with(context, "/hosts", "success", "Cancelled the join command for #{row.label}. It can't be used any more.")
        end

        def api_join : String
          Api.call(context) do
            fields = Params.from_request(context)
            tailscale = Params.bool(Params.text(fields, "tailscale"), true)
            bridge = Params.bool(Params.text(fields, "create_bridge", "bridge"), false)
            created = begin
              make_join(Params.text(fields, "name"), tailscale, bridge)
            rescue error : Remote::Join::Error
              raise Hotdish::VMs::ValidationError.new(error.message || "couldn't create the join command")
            end
            context.response.status_code = 201
            created.to_json_hash.to_json
          end
        end

        def remove_install : String
          id = request.matched_route.params["id"].to_i64?
          pending = id ? Remote::Installer::Pending.find(id) : nil
          return redirect_with(context, "/hosts", "error", "That install is already gone.") unless pending
          Remote::Installer::Pending.delete(pending.id)
          Hotdish::Audit.record("host.install.remove", actor(context), target: pending.address)
          redirect_with(context, "/hosts", "success", "Removed the pending install for #{pending.label}.")
        end

        def harden_now : String?
          harden(undo: false)
        end

        def undo_hardening : String?
          harden(undo: true)
        end

        def api_index : String
          context.response.content_type = "application/json"
          {hosts: Presenters::HostInventory.rows.map(&.to_json_hash)}.to_json
        end

        def api_update : String
          Api.call(context) do
            row = find_api() || raise Hotdish::VMs::NotFoundError.new("that host doesn't exist")
            fields = Params.from_request(context)
            accepts = Params.text(fields, "accepts_new_vms")
            memory = Params.text(fields, "return_memory")
            cpu_given = fields.has_key?("cpu_mode")
            if accepts.nil? && memory.nil? && !cpu_given
              raise Hotdish::VMs::ValidationError.new("say what to change: accepts_new_vms or return_memory as true or false, or cpu_mode as host-model, host-passthrough or empty for the default")
            end
            accepts_value = accepts.try { |raw| Params.bool(raw, true) }
            memory_value = memory.try { |raw| Params.bool(raw, true) }
            cpu_mode = Params.text(fields, "cpu_mode").presence
            Hotdish::VMs::HostDefaults.check_cpu_mode!(cpu_mode) if cpu_given
            accepts_value.try { |value| Hotdish::VMs::Intake.set(row.id, value, actor(context)) }
            memory_value.try { |value| Hotdish::VMs::HostDefaults.set_return_memory(row.id, value, actor(context)) }
            Hotdish::VMs::HostDefaults.set_cpu_mode(row.id, cpu_mode, actor(context)) if cpu_given
            updated = Presenters::HostInventory.rows.find { |entry| entry.id == row.id } || row
            {host: updated.to_json_hash}.to_json
          end
        end

        def api_add_ips : String
          Api.call(context) do
            row = find() || raise Hotdish::VMs::NotFoundError.new("that host doesn't exist")
            before = Hotdish::VMs::IpPool.free_count(row.id)
            subnet_id = self.class.create_pool(row.id, Params.from_request(context), actor(context))
            context.response.status_code = 201
            {subnet_id: subnet_id, added: Hotdish::VMs::IpPool.free_count(row.id) - before}.to_json
          end
        end

        def api_remove_ip : String
          Api.call(context) do
            row = find() || raise Hotdish::VMs::NotFoundError.new("that host doesn't exist")
            self.class.remove_address(row, request.matched_route.params["address_id"]?.try(&.to_i64?), actor(context))
            {ok: true}.to_json
          end
        end

        def panel_url : String
          configured = Settings.get("agent.public_url").to_s.strip
          return configured unless configured.empty?
          host = Remote.url_host(context.request.headers["Host"]? || "panel")
          _, port = Remote.split_address(Remote.listen_address)
          "https://#{host}:#{port}"
        end

        def back_path(row : Row, tab : String = "settings") : String
          RequestData.form(context)["back"]? == "host" ? Presenters::HostPresenter.path(row.id, tab) : "/hosts"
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
          row = find()
          tab = request.matched_route.params["tab"]? || ""
          context.response.headers["Cache-Control"] = "no-store"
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
          case page.tab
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
          details = Presenters::HostDetails.new(page)
          chart_controls = Presenters::ChartControls.build(page.range, page.charts, page.bandwidth)
          recent_rows = Presenters::JobRow.build_all(page.jobs, page.job_paths, page.job_places)
          application_layout = Presenters::ApplicationLayout.load(context)
          render "hosts/show.ecr"
        end

        def self.create_pool(host_id : Int64, fields : Params::Fields, actor : Hotdish::Audit::Actor) : Int64
          Hotdish::VMs::IpPool.add_addresses(
            host_id,
            Params.text(fields, "addresses") || "",
            Params.text(fields, "gateway") || "",
            Params.words(fields, "dns"),
            Presenters::HostPresenter.provider_macs(fields),
            actor,
            Hotdish::VMs::IpPool.parse_vlan(Params.text(fields, "vlan"))
          )
        end

        def add_ips : String
          row = find()
          return redirect_with(context, "/hosts", "error", "That host doesn't exist.") unless row
          fields = Params.from_form(RequestData.form(context))
          begin
            before = Hotdish::VMs::IpPool.free_count(row.id)
            self.class.create_pool(row.id, fields, actor(context))
            added = Hotdish::VMs::IpPool.free_count(row.id) - before
            redirect_with(context, Presenters::HostPresenter.path(row.id, "ips"), "success", "Added #{added} #{added == 1 ? "address" : "addresses"} to #{row.name}'s IP pool.")
          rescue error : Hotdish::VMs::Error
            redirect_with(context, "/system/network?host=#{row.id}", "error", Presenters::VMPresenter.sentence(error.message))
          end
        end

        def self.remove_address(row : Row, address_id : Int64?, actor : Hotdish::Audit::Actor) : Nil
          id = address_id || raise Hotdish::VMs::ValidationError.new("that isn't a valid address id")
          owned = Hotdish.db.reader.query_one?("SELECT COUNT(*) FROM ips i JOIN subnets s ON s.id = i.subnet_id WHERE i.id = ? AND s.host_id = ?", id, row.id, as: Int64) || 0_i64
          raise Hotdish::VMs::NotFoundError.new("that address isn't on #{row.name}") if owned == 0
          Hotdish::VMs::IpPool.remove_address(id, actor)
        end

        def remove_ip : String
          row = find()
          return redirect_with(context, "/hosts", "error", "That host doesn't exist.") unless row
          back = Params.text(Params.from_form(RequestData.form(context)), "back")
          back = Presenters::HostPresenter.path(row.id, "ips") unless back && back.starts_with?("/system/network")
          begin
            self.class.remove_address(row, request.matched_route.params["address_id"]?.try(&.to_i64?), actor(context))
            redirect_with(context, back, "success", "Removed the address from #{row.name}'s IP pool.")
          rescue error : Hotdish::VMs::Error
            redirect_with(context, back, "error", Presenters::VMPresenter.sentence(error.message))
          end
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

        def new_server(error : String? = nil, fields : Params::Fields = Params::Fields.new, via : String? = nil, created : Remote::Join::Created? = nil) : String
          title = "Add a host"
          nav = "hosts"
          via = via || (request.query_params["via"]? == "command" ? "command" : "ssh")
          context.page.scripts = created ? "js/system.js js/join.js" : "js/system.js"
          address = Remote::Installer::Request.field(fields, "address")
          port = Remote::Installer::Request.field(fields, "port").presence || "22"
          username = Remote::Installer::Request.field(fields, "username")
          name = Remote::Installer::Request.field(fields, "name")
          bridge = Remote::Installer::Request.field(fields, "bridge")
          create_bridge = fields.empty? || Remote::Installer::Request.flag(fields, "create_bridge")
          public_mode = Remote.public?
          use_tailscale = fields.empty? ? !public_mode : Remote::Installer::Request.wants_tailscale?(fields)
          auto_harden = Hotdish::HostHardening::Policy.auto?
          harden_summary = Hotdish::HostHardening::Policy.panel_choices.summary
          join_agent = install_panel_url()
          join_web = Remote::Join.web_base(context.request.headers["Host"]?, Web.https?(context), public_mode)
          join_note = created.try { |command| Remote::Join.note(command.row.trusted) }
          application_layout = Presenters::ApplicationLayout.load(context)
          render "hosts/new.ecr"
        end

        def move_page(error : String? = nil, address : String = "", url : String? = nil, outcomes : Array(Remote::Move::Outcome)? = nil) : String
          title = "Move the panel"
          nav = "hosts"
          current = Remote::Installer.panel_url
          registry = Remote::Controller.registry
          targets = Hotdish.db.reader.query_all("SELECT id FROM hosts WHERE kind = 'remote' ORDER BY name", as: Int64).compact_map { |id| Remote::PanelMove.target(id) }
          online = targets.to_h { |target| {target.id, registry.remote?(target.id).try(&.online?) || false} }
          moving_job = Remote::PanelMove.moving_job
          outcome_rows = outcomes.try { |items| Presenters::HostMove.rows(items, url) }
          application_layout = Presenters::ApplicationLayout.load(context)
          render "hosts/move.ecr"
        end

        def panel_move_page(error : String? = nil, address : String? = nil) : String
          id = request.matched_route.params["id"]?.try(&.to_i64?)
          target = id.try { |value| Remote::PanelMove.target(value) }
          return ErrorPages.not_found(context) unless target
          title = "Move the panel to #{target.name}"
          nav = "hosts"
          refusal = Remote::PanelMove.refusal(target.id)
          address ||= Remote::PanelMove.default_address(target)
          local_runs_vms = Remote.panel_role.all?
          agent_update_needed = refusal.try(&.includes?("too old")) || false
          application_layout = Presenters::ApplicationLayout.load(context)
          render "hosts/panel_move.ecr"
        end

        def start_panel_move : String
          id = request.matched_route.params["id"]?.try(&.to_i64?) || return panel_move_page()
          address = (RequestData.form(context)["address"]? || "").strip
          job_id = Remote::PanelMove.start(id, address, actor(context))
          Web.redirect(context, "/jobs/#{job_id}")
          ""
        rescue error : Remote::Error
          context.response.status_code = 422
          panel_move_page(Presenters::VMPresenter.sentence(error.message), address)
        end

        def move : String
          address = (RequestData.form(context)["address"]? || "").strip
          url, outcomes = Remote::Move.run(address, actor(context))
          move_page(nil, address, url, outcomes)
        rescue error : Remote::Error
          context.response.status_code = 422
          move_page(Presenters::VMPresenter.sentence(error.message), address || "")
        end

        def install_panel_url : String?
          header = context.request.headers["Host"]? || ""
          host = Remote.url_host(header)
          fallback = nil
          unless host.empty? || host.in?("localhost", "127.0.0.1", "[::1]") || host.matches?(/\A(?:127|10)\.|\A192\.168\./)
            _, port = (Remote.split_address(Remote.listen_address) rescue {"", Remote::DEFAULT_PORT})
            fallback = "https://#{host}:#{port}"
          end
          Remote::Installer.panel_url(fallback)
        end

        def make_join(name : String?, tailscale : Bool, bridge : Bool) : Remote::Join::Created
          agent = install_panel_url() || raise Remote::Join::Error.new("the panel doesn't know what address hosts should use to reach it. Set Public address under Settings, Defaults, like 203.0.113.10 or panel.your-tailnet.ts.net")
          web = Remote::Join.web_base(context.request.headers["Host"]?, Web.https?(context), Remote.public?)
          Remote::Join.create(name, tailscale, bridge, agent, web, actor(context))
        end

        def join_state : String
          context.response.content_type = "application/json"
          context.response.headers["Cache-Control"] = "no-store"
          id = request.matched_route.params["id"]?.try(&.to_i64?)
          Remote::Join.view(id ? Remote::Join.find(id) : nil).to_json
        end

        def create_join : String
          fields = Params.from_form(RequestData.form(context))
          tailscale = Remote::Installer::Request.wants_tailscale?(fields)
          bridge = Remote::Installer::Request.flag(fields, "create_bridge")
          name = Remote::Installer::Request.field(fields, "name")
          created = make_join(name, tailscale, bridge)
          new_server(nil, fields, "command", created)
        rescue error : Remote::Join::Error
          context.response.status_code = 422
          new_server(Presenters::VMPresenter.sentence(error.message), fields || Params::Fields.new, "command")
        end

        def install_server : String?
          fields = Params.from_form(RequestData.form(context))
          begin
            request = Remote::Installer::Request.from_fields(fields)
            if !request.tailscale && !Remote.public?
              raise Remote::Installer::ValidationError.new(Remote::Installer.needs_public_message)
            end
            url = install_panel_url() || raise Remote::Installer::ValidationError.new("the panel doesn't know what address hosts should use to reach it. Set Public address under Settings, Defaults, like 203.0.113.10 or panel.your-tailnet.ts.net")
            pending_id = Remote::Installer::Pending.save(request)
            job_id = Remote::Installer.start(request, actor(context), url, pending_id)
            redirect_with(context, "/jobs/#{job_id}", "success", "Installing on #{request.address}. The log is below. If it fails, retry it from the Hosts page.")
          rescue error : Remote::Installer::ValidationError
            context.response.status_code = 422
            fields.delete("password")
            fields.delete("private_key")
            new_server(error.message, fields)
          end
        end

        def retry_install : String?
          id = request.matched_route.params["id"].to_i64?
          pending = id ? Remote::Installer::Pending.find(id) : nil
          return redirect_with(context, "/hosts", "error", "That install is already gone.") unless pending
          return redirect_with(context, "/jobs/#{pending.job_id}", "info", "#{pending.label} is already being installed.") if !pending.failed? && pending.job_id
          request = Remote::Installer::Pending.request_for(pending.id) || return redirect_with(context, "/hosts", "error", "That install is already gone.")
          url = install_panel_url() || return redirect_with(context, "/hosts", "error", "The panel doesn't know what address hosts should use to reach it. Set Public address under Settings, Defaults.")
          job_id = Remote::Installer.start(request, actor(context), url, pending.id)
          redirect_with(context, "/jobs/#{job_id}", "success", "Retrying the install on #{pending.label}.")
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

        def find : Row?
          id = request.matched_route.params["id"]?.try(&.to_i64?)
          id ? Presenters::HostInventory.rows.find { |row| row.id == id } : nil
        end

        def find_api : Row?
          ref = request.matched_route.params["id"]?.try(&.strip) || ""
          id = ref.to_i64?
          id ? Presenters::HostInventory.rows.find { |row| row.id == id } : Presenters::HostInventory.rows.find { |row| row.name == ref }
        end

        def save_new_vms : String?
          row = find()
          return redirect_with(context, "/hosts", "error", "That host doesn't exist.") unless row
          on = RequestData.form(context)["on"]? == "1"
          Hotdish::VMs::Intake.set(row.id, on, actor(context))
          message = on ? "#{row.name} accepts new VMs again." : "#{row.name} won't accept new VMs. The ones already on it keep running."
          redirect_with(context, Presenters::HostPresenter.path(row.id, "settings"), "success", message)
        end

        def save_vm_defaults : String?
          row = find()
          return redirect_with(context, "/hosts", "error", "That host doesn't exist.") unless row
          mode = RequestData.form(context)["cpu_mode"]?.presence
          memory = RequestData.form(context)["return_memory"]? == "true"
          begin
            Hotdish::VMs::HostDefaults.set_cpu_mode(row.id, mode, actor(context)) unless mode == row.cpu_mode
            Hotdish::VMs::HostDefaults.set_return_memory(row.id, memory, actor(context)) unless memory == row.return_memory
          rescue error : Hotdish::VMs::ValidationError
            return redirect_with(context, Presenters::HostPresenter.path(row.id, "settings"), "error", Presenters::VMPresenter.sentence(error.message))
          end
          redirect_with(context, Presenters::HostPresenter.path(row.id, "settings"), "success", "Saved. New VMs on #{row.name} get these, and VMs already on it keep what they have.")
        end

        def remove : String?
          row = find()
          return redirect_with(context, "/hosts", "error", "That host doesn't exist.") unless row
          if message = Presenters::HostInventory.removal_error(row, RequestData.form(context)["confirm"]? || "")
            return redirect_with(context, "/hosts", "error", message)
          end
          Hotdish::Hosts::Removal.delete(row.id)
          Hotdish::Audit.record("host.remove", actor(context), target: "host:#{row.name}")
          redirect_with(context, "/hosts", "success", "Removed #{row.name}. Its agent can't connect to the panel any more.")
        end

        def save_s3 : String?
          row = find()
          return redirect_with(context, "/hosts", "error", "That host doesn't exist.") unless row
          return redirect_with(context, "/hosts", "error", "The local host uses the panel's S3 settings, so there's nothing to set here.") if row.local?
          box = Hotdish.secret_box
          if RequestData.form(context)["clear"]?
            Hotdish.db.writer.exec("UPDATE hosts SET s3_access_key = NULL, s3_secret_key = NULL, s3_prefix = NULL WHERE id = ?", row.id)
            Hotdish::Audit.record("host.s3_cleared", actor(context), target: "host:#{row.name}")
            Remote::Controller.push_config(row.id)
            return redirect_with(context, back_path(row), "success", "#{row.name} uses the panel's S3 key again.")
          end
          access = (RequestData.form(context)["s3_access_key"]? || "").strip
          secret = (RequestData.form(context)["s3_secret_key"]? || "").strip
          prefix = (RequestData.form(context)["s3_prefix"]? || "").strip.strip('/')
          if access.empty? && secret.empty? && row.s3_custom
            Hotdish.db.writer.exec("UPDATE hosts SET s3_prefix = ? WHERE id = ?", prefix.empty? ? nil : prefix, row.id)
            Hotdish::Audit.record("host.s3_set", actor(context), target: "host:#{row.name}")
            Remote::Controller.push_config(row.id)
            return redirect_with(context, back_path(row), "success", "Saved the S3 prefix for #{row.name} and sent it to the host.")
          end
          if access.empty? || secret.empty?
            return redirect_with(context, back_path(row), "error", "Enter both the access key and the secret key.")
          end
          Hotdish.db.writer.exec("UPDATE hosts SET s3_access_key = ?, s3_secret_key = ?, s3_prefix = ? WHERE id = ?", box.encrypt(access), box.encrypt(secret), prefix.empty? ? nil : prefix, row.id)
          Hotdish::Audit.record("host.s3_set", actor(context), target: "host:#{row.name}")
          Remote::Controller.push_config(row.id)
          redirect_with(context, back_path(row), "success", "Saved the S3 key for #{row.name} and sent it to the host.")
        end

        def harden(undo : Bool) : String?
          row = find()
          return redirect_with(context, "/hosts", "error", "That host doesn't exist.") unless row
          path = Presenters::HostPresenter.path(row.id, "security")
          if undo
            typed = (RequestData.form(context)["confirm_name"]? || "").strip
            return redirect_with(context, path, "error", "Type #{row.name} to confirm undoing the hardening.") unless typed == row.name
          end
          return redirect_with(context, path, "error", "#{row.name} isn't connected right now.") unless Hotdish::Hosts.get?(row.id)
          if running = Hotdish::HostHardening.running_job(row.id)
            return redirect_with(context, "/jobs/#{running}", "info", "#{row.name} already has a hardening job running. Follow along below.")
          end
          if !undo && (checks = Hotdish::HostHardening.cached(row.id)) && !Hotdish::HostHardening::Checklist.current?(checks)
            return redirect_with(context, path, "error", Presenters::VMPresenter.sentence(Hotdish::HostHardening.outdated_message(row.name)))
          end
          if !undo && !Hotdish::HostHardening::Policy.effective(row.id).factory? && !Hotdish::HostHardening.choices_supported?(row.id)
            return redirect_with(context, path, "error", Presenters::VMPresenter.sentence(Hotdish::HostHardening::Choices.update_message(row.name)))
          end
          job_id = undo ? Hotdish::HostHardening.undo(row.id, row.name, actor(context)) : Hotdish::HostHardening.harden(row.id, row.name, actor(context))
          redirect_with(context, "/jobs/#{job_id}", "success", undo ? "Undoing the hardening on #{row.name}." : "Hardening #{row.name}. Follow along below.")
        end

        def save_choices : String?
          row = find()
          return redirect_with(context, "/hosts", "error", "That host doesn't exist.") unless row
          path = Presenters::HostPresenter.path(row.id, "security")
          policy = Hotdish::HostHardening::Policy
          begin
            overrides = Forms::HardeningChoices.parse(RequestData.form(context))
            choices = policy.resolve(policy.defaults, overrides, row.tailscale, row.local? ? policy.agent_port_for_local : 0)
            choices.validate!(row.tailscale)
          rescue error : Hotdish::HostHardening::ChoiceError
            return redirect_with(context, path, "error", Presenters::VMPresenter.sentence(error.message || "Those choices conflict with each other."))
          end
          unless choices.factory? || Hotdish::HostHardening.choices_supported?(row.id)
            return redirect_with(context, path, "error", Presenters::VMPresenter.sentence(Hotdish::HostHardening::Choices.update_message(row.name)))
          end
          job_id = Hotdish::HostHardening.save_choices(row.id, row.name, overrides, actor(context))
          if job_id
            redirect_with(context, "/jobs/#{job_id}", "success", "Saved. Applying the new choices to #{row.name}. If the panel can't reach the host afterwards, the change rolls back on its own.")
          else
            redirect_with(context, path, "success", Hotdish::HostHardening.hardened?(row.id) ? "Saved. Press Apply to push the new choices to #{row.name}." : "Saved. Harden will use these choices on #{row.name}.")
          end
        end

        def tailscale_ssh : String?
          row = find()
          return redirect_with(context, "/hosts", "error", "That host doesn't exist.") unless row
          path = Presenters::HostPresenter.path(row.id, "security")
          live = Hotdish::Hosts.get?(row.id)
          return redirect_with(context, path, "error", "#{row.name} isn't connected right now.") unless live
          turn_on = RequestData.form(context)["on"]? == "1"
          state = live.set_tailscale_ssh(turn_on)
          Hotdish::HostCache.store_tailscale_ssh(row.id, state)
          Hotdish::Audit.record("host.tailscale_ssh", actor(context), target: row.name, details: {"on" => turn_on.to_s})
          message = state == "on" ? "Tailscale SSH is on for #{row.name}. From your tailnet: ssh root@#{row.connected_from || row.name}" : "Tailscale SSH is off for #{row.name}."
          redirect_with(context, path, "success", message)
        rescue error : Host::Error | Remote::Error
          redirect_with(context, row ? Presenters::HostPresenter.path(row.id, "security") : "/hosts", "error", Presenters::VMPresenter.sentence(error.message || "couldn't change Tailscale SSH"))
        end

        def vm_firewalls : String?
          row = find()
          return redirect_with(context, "/hosts", "error", "That host doesn't exist.") unless row
          path = Presenters::HostPresenter.path(row.id, "security")
          live = Hotdish::Hosts.get?(row.id)
          return redirect_with(context, path, "error", "#{row.name} isn't connected right now.") unless live
          turn_on = RequestData.form(context)["on"]? == "1"
          state = live.set_vm_firewalls(turn_on)
          Hotdish::Audit.record("host.vm_firewalls", actor(context), target: row.name, details: {"on" => turn_on.to_s})
          message = state == "on" ? "VM firewalls are on for #{row.name}. Every VM's traffic on #{row.name} now goes through its firewall. Watch your VMs for a few minutes, and turn this off if any of them stop answering." : "VM firewalls are off for #{row.name}. VM traffic no longer goes through its firewall."
          redirect_with(context, path, "success", message)
        rescue error : Host::Error | Remote::Error
          redirect_with(context, row ? Presenters::HostPresenter.path(row.id, "security") : "/hosts", "error", Presenters::VMPresenter.sentence(error.message || "couldn't change VM firewalls"))
        end

        def upgrade : String?
          row = find()
          return redirect_with(context, "/hosts", "error", "That host doesn't exist.") unless row
          return redirect_with(context, "/hosts", "error", "The local host runs the panel's own binary, so it upgrades when the panel does.") if row.local?
          job_id = Remote::Controller.upgrade_agent(row.id, actor(context))
          redirect_with(context, "/jobs/#{job_id}", "success", "Updating the agent on #{row.name}. Follow along below.")
        rescue error : Host::Error | Remote::Error
          redirect_with(context, "/hosts", "error", error.message || "Couldn't start the agent upgrade.")
        end
      end
    end
  end
end
