require "../controller"
require "json"
require "../helpers"
require "../params"
require "../presenters/vm_presenter"
require "../api"
require "../pages"
require "../../vms/scripts"

module Hotdish
  module Web
    module Controllers
      class ScriptsController < Controller
        Log = ::Log.for("web.scripts")

        def self.routes : Nil
          Amber::Server.router.draw :web do
            route :get, "/scripts", Hotdish::Web::Controllers::ScriptsController, :index
            route :head, "/scripts", Hotdish::Web::Controllers::ScriptsController, :index
            route :get, "/scripts/new", Hotdish::Web::Controllers::ScriptsController, :new_script
            route :head, "/scripts/new", Hotdish::Web::Controllers::ScriptsController, :new_script
            route :post, "/scripts", Hotdish::Web::Controllers::ScriptsController, :create
            route :get, "/scripts/:id/edit", Hotdish::Web::Controllers::ScriptsController, :edit
            route :head, "/scripts/:id/edit", Hotdish::Web::Controllers::ScriptsController, :edit
            route :post, "/scripts/:id", Hotdish::Web::Controllers::ScriptsController, :update
            route :post, "/scripts/:id/delete", Hotdish::Web::Controllers::ScriptsController, :delete
            route :get, "/api/v1/scripts", Hotdish::Web::Controllers::ScriptsController, :api_index
            route :head, "/api/v1/scripts", Hotdish::Web::Controllers::ScriptsController, :api_index
            route :post, "/api/v1/scripts", Hotdish::Web::Controllers::ScriptsController, :api_create
            route :post, "/api/v1/scripts/:id", Hotdish::Web::Controllers::ScriptsController, :api_update
            route :post, "/api/v1/scripts/:id/delete", Hotdish::Web::Controllers::ScriptsController, :api_delete
          end
        end

        def new_script : String
          form_page(nil)
        end

        def api_index : String
          Api.call(context) { {scripts: Hotdish::VMs::Scripts.all.map { |script| script_json(script) }}.to_json }
        end

        def api_create : String
          Api.call(context) do
            fields = Params.from_request(context)
            script = Hotdish::VMs::Scripts.create(Params.text(fields, "name") || "", body_of(fields) || "", actor(context))
            response.status_code = 201
            {script: script_json(script)}.to_json
          end
        end

        def api_update : String
          Api.call(context) do
            script = find!()
            fields = Params.from_request(context)
            saved = Hotdish::VMs::Scripts.update(script.id, Params.text(fields, "name") || script.name, body_of(fields) || script.body, actor(context))
            {script: script_json(saved)}.to_json
          end
        end

        def api_delete : String
          Api.call(context) do
            script = find!()
            Hotdish::VMs::Scripts.delete(script.id, actor(context))
            {ok: true}.to_json
          end
        end

        def script_json(script : Hotdish::VMs::Script) : NamedTuple
          {id: script.id, name: script.name, body: script.body, builtin: script.builtin?, created_at: script.created_at, updated_at: script.updated_at}
        end

        def body_of(fields : Params::Fields) : String?
          value = fields["body"]?
          value.is_a?(String) ? value : nil
        end

        def find : Hotdish::VMs::Script?
          id = request.matched_route.params["id"]?.try(&.to_i64?)
          id ? Hotdish::VMs::Scripts.find?(id) : nil
        end

        def find! : Hotdish::VMs::Script
          find() || raise Hotdish::VMs::NotFoundError.new("no script with that ID")
        end

        def not_found : String
          Pages.not_found(context, "scripts", "Script not found", "There's no script with that ID.", "/scripts", "Back to startup scripts")
        end

        def index : String
          title = "Startup scripts"
          nav = "scripts"
          scripts = Hotdish::VMs::Scripts.all
          application_layout = Presenters::ApplicationLayout.load(context)
          render "scripts/index.ecr"
        end

        def form_page(script : Hotdish::VMs::Script?, name : String = script.try(&.name) || "", body : String = script.try(&.body) || "", error : String? = nil) : String
          title = script ? "Edit #{script.name}" : "New startup script"
          nav = "scripts"
          application_layout = Presenters::ApplicationLayout.load(context)
          render "scripts/form.ecr"
        end

        def create : String
          name = (RequestData.form(context)["name"]? || "").strip
          body = RequestData.form(context)["body"]? || ""
          begin
            script = Hotdish::VMs::Scripts.create(name, body, actor(context))
            redirect_with(context, "/scripts", "success", "Saved #{script.name}.")
          rescue error : Hotdish::VMs::Error
            response.status_code = 422
            form_page(nil, name, body, Presenters::VMPresenter.sentence(error.message))
          end
        end

        def edit : String
          script = find()
          return not_found() unless script
          form_page(script)
        end

        def update : String
          script = find()
          return not_found() unless script
          name = script.builtin? ? script.name : (RequestData.form(context)["name"]? || "").strip
          body = RequestData.form(context)["body"]? || ""
          begin
            saved = Hotdish::VMs::Scripts.update(script.id, name, body, actor(context))
            redirect_with(context, "/scripts", "success", "Saved #{saved.name}.")
          rescue error : Hotdish::VMs::Error
            response.status_code = 422
            form_page(script, name, body, Presenters::VMPresenter.sentence(error.message))
          end
        end

        def delete : String
          script = find()
          return not_found() unless script
          begin
            Hotdish::VMs::Scripts.delete(script.id, actor(context))
            redirect_with(context, "/scripts", "success", "Deleted #{script.name}.")
          rescue error : Hotdish::VMs::Error
            redirect_with(context, "/scripts", "error", Presenters::VMPresenter.sentence(error.message))
          end
        end
      end
    end
  end
end
