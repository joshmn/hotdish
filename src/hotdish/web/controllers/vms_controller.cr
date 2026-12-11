require "./vm_resource_controller"
require "../controller"
require "json"
require "uri"
require "../helpers"
require "../params"
require "../presenters/records"
require "../presenters/vm_page"
require "../presenters/chart_controls"
require "../presenters/vm_details"
require "../presenters/vm_creation"
require "../presenters/vm_move"
require "../presenters/job_text"
require "../presenters/vm_presenter"
require "../presenters/vm_events"
require "../api"
require "../pages"
require "../presenters/delete_preview"
require "../presenters/setup_steps"
require "../presenters/vm_list"
require "../bulk_actions"
require "../presenters/placement_presenter"
require "../presenters/new_vm_sections"
require "../../vms/service"
require "../../vms/import"
require "../../vms/service/guest"
require "../../vms/service/resize"
require "../../vms/service/run_scripts"
require "../../vms/service/integrations"
require "../../vms/service/reinstall"
require "../../vms/move"
require "../../vms/service/password"
require "../../vms/service/setup"
require "../../vms/service/limits"
require "../../vms/service/config"
require "../../vms/restarts"
require "../../firewalls"

module Hotdish
  module Web
    module Controllers
      class VMsController < VMResourceController
        Log = ::Log.for("web.vms")

        def self.routes : Nil
          Amber::Server.router.draw :web do
            route :get, "/vms", Hotdish::Web::Controllers::VMsController, :index
            route :head, "/vms", Hotdish::Web::Controllers::VMsController, :index
            route :get, "/vms/new", Hotdish::Web::Controllers::VMsController, :new_vm
            route :head, "/vms/new", Hotdish::Web::Controllers::VMsController, :new_vm
            route :get, "/vms/new/name", Hotdish::Web::Controllers::VMsController, :suggest_name
            route :head, "/vms/new/name", Hotdish::Web::Controllers::VMsController, :suggest_name
            route :post, "/vms", Hotdish::Web::Controllers::VMsController, :create
            route :post, "/vms/bulk", Hotdish::Web::Controllers::VMsController, :bulk
            route :post, "/api/v1/vms/bulk", Hotdish::Web::Controllers::VMsController, :api_bulk
            route :get, "/vms/:name", Hotdish::Web::Controllers::VMsController, :show
            route :head, "/vms/:name", Hotdish::Web::Controllers::VMsController, :show
            route :get, "/vms/:name/settings/:section", Hotdish::Web::Controllers::VMsController, :show
            route :head, "/vms/:name/settings/:section", Hotdish::Web::Controllers::VMsController, :show
            route :get, "/api/v1/vms/:name/events", Hotdish::Web::Controllers::VMsController, :api_events
            route :head, "/api/v1/vms/:name/events", Hotdish::Web::Controllers::VMsController, :api_events
            route :get, "/api/v1/vms", Hotdish::Web::Controllers::VMsController, :api_index
            route :head, "/api/v1/vms", Hotdish::Web::Controllers::VMsController, :api_index
            route :get, "/api/v1/os", Hotdish::Web::Controllers::VMsController, :api_os
            route :head, "/api/v1/os", Hotdish::Web::Controllers::VMsController, :api_os
            route :get, "/api/v1/vms/placement", Hotdish::Web::Controllers::VMsController, :api_placement
            route :head, "/api/v1/vms/placement", Hotdish::Web::Controllers::VMsController, :api_placement
            route :get, "/api/v1/vms/:name", Hotdish::Web::Controllers::VMsController, :api_show
            route :head, "/api/v1/vms/:name", Hotdish::Web::Controllers::VMsController, :api_show
            route :post, "/api/v1/vms", Hotdish::Web::Controllers::VMsController, :api_create
          end
        end

        def self.page_routes : Nil
          Amber::Server.router.draw :web do
            route :get, "/vms/:name/:tab", Hotdish::Web::Controllers::VMsController, :show
            route :head, "/vms/:name/:tab", Hotdish::Web::Controllers::VMsController, :show
          end
        end

        def new_vm : String
          wanted = request.query_params["host"]?.try(&.strip).presence
          host_id = wanted.try { |value| Presenters::VMPresenter.host_rows.find { |row| row.id.to_s == value || row.name == value }.try(&.id) }
          new_page(Forms::CreateForm.defaults.copy_with(name: Hotdish::VMs::NameIdeas.suggest, host_id: host_id))
        end

        def suggest_name : String
          response.content_type = "text/plain"
          response.headers["Cache-Control"] = "no-store"
          Hotdish::VMs::NameIdeas.suggest
        end

        def api_events : String
          Api.vm(context) do |vm|
            from, to = Presenters::VmEvents.window(request.query_params["from"]?, request.query_params["to"]?)
            {events: Presenters::VmEvents.for(vm, from, to)}.to_json
          rescue error : Presenters::VmEvents::SpanError
            Api.fail(context, 400, error.message.to_s)
          end
        end

        def api_index : String
          Api.call(context) { {vms: Presenters::VMPresenter.rows(Hotdish::VMs::Repo.all).map { |row| Presenters::VMPresenter.json(row) }}.to_json }
        end

        def api_os : String
          Api.call(context) { {os: Presenters::VMPresenter.os_json}.to_json }
        end

        def api_placement : String
          Api.call(context) do
            response.headers["Cache-Control"] = "no-store"
            fields = Params.from_form(request.query_params)
            Presenters::PlacementPresenter.from_fields(fields, Presenters::VMPresenter.host_rows).to_json
          end
        end

        def api_show : String
          Api.vm(context) { |vm| {vm: Presenters::VMPresenter.current_json(vm)}.to_json }
        end

        def api_create : String
          Api.call(context) do
            fields = Params.from_request(context)
            choice = Params.password_choice(fields)
            vm, job_id = Hotdish::VMs::Service.create(Params.create(fields, choice), actor(context))
            response.status_code = 201
            if generated = choice.generated
              response.headers["Cache-Control"] = "no-store"
              {job_id: job_id, vm: Presenters::VMPresenter.current_json(vm), password: generated}.to_json
            else
              {job_id: job_id, vm: Presenters::VMPresenter.current_json(vm)}.to_json
            end
          end
        end

        def show(error : String? = nil, agent_dead : Bool = false, forced_tab : String? = nil) : String
          vm_page(error, agent_dead, forced_tab)
        end

        def index : String
          title = "VMs"
          nav = "vms"
          hosts = Presenters::VMPresenter.host_rows
          list = Presenters::VmList::Params.from(request.query_params)
          os_labels = Presenters::VMPresenter.os_labels
          now = Time.utc.to_unix
          all_rows = Presenters::VMPresenter.rows(Hotdish::VMs::Repo.all)
          systems = Presenters::VmList.systems(all_rows, os_labels)
          systems << list.system unless list.system.empty? || systems.includes?(list.system)
          counts = {
            "all"       => all_rows.size,
            "running"   => all_rows.count { |row| row.state == "running" },
            "stopped"   => all_rows.count { |row| row.state == "shut_off" },
            "attention" => all_rows.count(&.needs_attention?),
          }
          rows = Presenters::VmList.sort(Presenters::VmList.filter(all_rows, list, os_labels, now), list)
          filtered = list.filtered?
          since = Hotdish::VMs::Repo.state_changed_all
          failed_times = Presenters::VmList.failed_at(rows.select(&.backup_failed).map(&.vm.id))
          step_notes = rows.select { |row| row.state == "provisioning" }.to_h { |row| {row.vm.id, Presenters::SetupSteps.progress_for(row.vm, Presenters::VmList.os_label(row, os_labels))} }
          left_alone = Hotdish::VMs::Import.ignored
          skipped = left_alone.map(&.uuid).to_set
          outside = hosts.flat_map do |host|
            report = Hotdish::VMs::Drift.last_report(host.id).try(&.[0])
            domains = report ? report.unknown_domains.reject { |domain| skipped.includes?(domain.uuid) } : [] of Hotdish::HostTypes::DomainInfo
            domains.map { |domain| {host, domain} }
          end
          host_names = hosts.to_h { |host| {host.id, host.name} }
          context.page.scripts = "js/vms.js js/vm_list.js"
          extra_disks = Hotdish::VMs::Disks.totals
          search_filters = list.to_h.reject("q")
          host_filter_name = hosts.find { |entry| entry.id == list.host }.try(&.name)
          application_layout = Presenters::ApplicationLayout.load(context)
          render "vms/index.ecr"
        end

        def bulk : String
          fields = Params.from_form(RequestData.form(context))
          back = Presenters::VmList::Params.from(RequestData.form(context)).path
          begin
            outcome = BulkActions.run(Params.text(fields, "action") || "", Params.list(fields, "vm_names") || [] of String, actor(context))
            redirect_with(context, back, outcome.flash_kind, outcome.flash_text)
          rescue error : Hotdish::VMs::ValidationError
            redirect_with(context, back, "danger", Presenters::VMPresenter.sentence(error.message))
          end
        end

        def api_bulk : String
          Api.call(context) do
            fields = Params.from_request(context)
            BulkActions.run(Params.text(fields, "action") || "", Params.list(fields, "vm_names") || [] of String, actor(context)).to_json
          end
        end

        def new_page(form : Forms::CreateForm = Forms::CreateForm.defaults, errors : Array(String) = [] of String) : String
          title = "New VM"
          nav = "vms"
          hosts = Presenters::VMPresenter.host_rows
          open_ids = hosts.select(&.accepts_new_vms).map(&.id).to_set
          images = Hotdish::VMs::Images.enabled
          saved_scripts = Hotdish::VMs::Scripts.all.reject(&.builtin?)
          firewalls = Hotdish::Firewalls::Repo.all
          keys = Hotdish::SSHKeys.all
          free_addresses, ip_truncated = Presenters::VMPresenter.free_addresses(nil)
          free_addresses = free_addresses.select { |free| open_ids.includes?(free.host_id) }
          private_choices = Presenters::VMPresenter.private_choices.select { |choice| open_ids.includes?(choice.host_id) }
          placement = Presenters::PlacementPresenter.for_form(form, hosts)
          context.page.scripts = "js/vms.js js/new_vm.js"
          creation = Presenters::VMCreation.new(form, errors, hosts, keys, free_addresses, private_choices, firewalls, saved_scripts, placement)
          application_layout = Presenters::ApplicationLayout.load(context)
          render "vms/new.ecr"
        end

        def create : String
          fields = Params.from_form(RequestData.form(context))
          begin
            choice = Params.password_choice(fields)
            params = Params.create(fields, choice)
            vm, _job_id = Hotdish::VMs::Service.create(params, actor(context))
            if generated = choice.generated
              flash(context, "success", "Creating #{vm.name}.")
              return password_page(vm, generated, true, params.ssh_password)
            end
            redirect_with(context, Presenters::VMPresenter.path(vm.name), "success", "Creating #{vm.name}.")
          rescue error : Hotdish::VMs::CapacityError
            response.status_code = 409
            new_page(Forms::CreateForm.from_fields(fields), error.reasons.map { |reason| Presenters::VMPresenter.sentence(reason) })
          rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
            Log.warn { "couldn't create a VM: #{error.message}" }
            response.status_code = Api.status_for(error)
            new_page(Forms::CreateForm.from_fields(fields), [Presenters::VMPresenter.sentence(error.message)])
          end
        end
      end
    end
  end
end
