require "../controller"
require "json"
require "../helpers"
require "../presenters/params"
require "../presenters/vm_presenter"
require "../presenters/api"
require "../../vms/import"
require "../../vms/service/import"

module Hotdish
  module Web
    module Controllers
      class BringInController < Controller
        Log = ::Log.for("web.bring_in")

        def self.routes : Nil
          get "/hosts/:id/bring-in" do |env|
            Hotdish::Web::Controllers::BringInController.new(env).page
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/hosts/:id/bring-in" do |env|
            Hotdish::Web::Controllers::BringInController.new(env).start
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/hosts/:id/outside/ignore" do |env|
            Hotdish::Web::Controllers::BringInController.new(env).ignore
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/hosts/:id/outside/unignore" do |env|
            Hotdish::Web::Controllers::BringInController.new(env).unignore
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/api/v1/hosts/:id/bring-in" do |env|
            Hotdish::Web::Controllers::BringInController.new(env).api_survey
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/hosts/:id/bring-in" do |env|
            Hotdish::Web::Controllers::BringInController.new(env).api_start
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/hosts/:id/outside/ignore" do |env|
            Hotdish::Web::Controllers::BringInController.new(env).api_ignore
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/hosts/:id/outside/unignore" do |env|
            Hotdish::Web::Controllers::BringInController.new(env).api_unignore
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
        end

        def ignore : String
          leave_alone(true)
        end

        def unignore : String
          leave_alone(false)
        end

        def api_survey : String
          Api.call(context) { survey_json(Hotdish::VMs::Import.survey(host_id())) }
        end

        def api_start : String
          Api.call(context) do
            fields = Params.from_request(context)
            job_id = Hotdish::VMs::Service.bring_in(host_id(), picks(fields), actor(context), Params.restart_at(fields))
            response.status_code = 202
            {job_id: job_id}.to_json
          end
        end

        def api_ignore : String
          Api.call(context) do
            Hotdish::VMs::Import.ignore(host_id(), Params.text(Params.from_request(context), "name") || "", actor(context))
            {ok: true}.to_json
          end
        end

        def api_unignore : String
          Api.call(context) do
            Hotdish::VMs::Import.unignore(host_id(), Params.text(Params.from_request(context), "uuid") || "", actor(context))
            {ok: true}.to_json
          end
        end

        def page(error : String? = nil) : String
          id = context.params.url["id"].to_i64?
          name = id && Hotdish.db.reader.query_one?("SELECT name FROM hosts WHERE id = ?", id, as: String)
          return Pages.not_found(context, "hosts", "Host not found", "That host doesn't exist.", "/hosts", "Back to hosts") unless id && name
          host_name = name
          host_id = id
          survey = nil.as(Hotdish::VMs::Import::Survey?)
          problem = nil.as(String?)
          begin
            survey = Hotdish::VMs::Import.survey(host_id)
          rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
            problem = VMPresenter.sentence(error.message)
          end
          title = "Bring in VMs"
          nav = "hosts"
          env = context
          render "src/views/hosts/bring_in.ecr", "src/views/layout.ecr"
        end

        def start : String
          id = host_id()
          fields = Params.from_form(context.params.body)
          at = nil.as(Time?)
          if Params.text(fields, "restart") == "schedule"
            at = Params.restart_at(fields) || raise Hotdish::VMs::ValidationError.new("pick a time for the restart")
          end
          job_id = Hotdish::VMs::Service.bring_in(id, picks(fields), actor(context), at)
          message = at ? "Bringing the VMs in. They restart onto Hot Dish's setup at #{timestamp(at.to_unix)}." : "Bringing the VMs in. Restart each one from its page when it suits you."
          redirect_with(context, "/jobs/#{job_id}", "success", message)
        rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
          Log.warn { "couldn't start bringing in vms: #{error.message}" }
          page(VMPresenter.sentence(error.message))
        end

        def leave_alone(ignore : Bool) : String
          id = host_id()
          fields = Params.from_form(context.params.body)
          if ignore
            name = Params.text(fields, "name") || ""
            Hotdish::VMs::Import.ignore(id, name, actor(context))
            redirect_with(context, back(fields), "success", "Hot Dish will leave #{name} alone.")
          else
            Hotdish::VMs::Import.unignore(id, Params.text(fields, "uuid") || "", actor(context))
            redirect_with(context, back(fields), "success", "Hot Dish will list that VM again.")
          end
        rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
          redirect_with(context, back(Params.from_form(context.params.body)), "error", VMPresenter.sentence(error.message))
        end

        def picks(fields : Params::Fields) : Array(Hotdish::VMs::Service::ImportPick)
          (Params.list(fields, "vms") || [] of String).map do |name|
            Hotdish::VMs::Service::ImportPick.new(name, Params.text(fields, "user_#{name}") || "")
          end
        end

        private def back(fields : Params::Fields) : String
          Params.text(fields, "back") == "vms" ? "/vms" : "/system/drift"
        end

        private def host_id : Int64
          id = context.params.url["id"].to_i64?
          found = id && Hotdish.db.reader.query_one?("SELECT id FROM hosts WHERE id = ?", id, as: Int64)
          found || raise Hotdish::VMs::NotFoundError.new("that host doesn't exist")
        end

        private def survey_json(survey : Hotdish::VMs::Import::Survey) : String
          {
            host_id:    survey.host_id,
            notes:      survey.notes,
            pools:      survey.pools.map { |pool| {subnet: pool.cidr, addresses: pool.addresses, gateway: pool.gateway, kept_free: pool.excluded} },
            candidates: survey.candidates.map do |candidate|
              {
                name:      candidate.name,
                state:     candidate.look.info.state.to_s.underscore,
                ready:     candidate.ready?,
                addresses: candidate.bare_addresses,
                os:        candidate.profile.try(&.label),
                users:     candidate.look.users,
                blockers:  candidate.blockers,
                notes:     candidate.notes,
              }
            end,
          }.to_json
        end
      end
    end
  end
end
