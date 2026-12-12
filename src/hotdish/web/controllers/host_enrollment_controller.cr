require "./host_resource_controller"
require "../../remote/enrollment"
require "../../remote/installer"
require "../../remote/join"

module Hotdish
  module Web
    module Controllers
      class HostEnrollmentController < HostResourceController
        def self.routes : Nil
          Amber::Server.router.draw :web do
            route :get, "/hosts/new", HostEnrollmentController, :new_server
            route :head, "/hosts/new", HostEnrollmentController, :new_server
            route :post, "/hosts/install", HostEnrollmentController, :install_server
            route :post, "/hosts/join", HostEnrollmentController, :create_join
            route :get, "/hosts/joins/:id", HostEnrollmentController, :join_state
            route :head, "/hosts/joins/:id", HostEnrollmentController, :join_state
            route :post, "/hosts/joins/:id/cancel", HostEnrollmentController, :cancel_join
            route :post, "/api/v1/hosts/join", HostEnrollmentController, :api_join
            route :post, "/hosts/installs/:id/retry", HostEnrollmentController, :retry_install
            route :post, "/hosts/installs/:id/remove", HostEnrollmentController, :remove_install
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

        def install_panel_url : String?
          header = context.request.headers["Host"]? || ""
          host = Remote.dial_host(header)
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
      end
    end
  end
end
