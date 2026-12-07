require "kemal"
require "json"
require "../helpers"
require "../presenters/params"
require "../presenters/vm_presenter"
require "../presenters/api"
require "../../vms/import"
require "../../vms/service/import"

module Hotdish
  module Web
    module Routes
      module BringIn
        extend Helpers

        Log = ::Log.for("web.bring_in")

        def self.draw : Nil
          get "/hosts/:id/bring-in" do |env|
            page(env)
          end

          post "/hosts/:id/bring-in" do |env|
            start(env)
          end

          post "/hosts/:id/outside/ignore" do |env|
            leave_alone(env, true)
          end

          post "/hosts/:id/outside/unignore" do |env|
            leave_alone(env, false)
          end

          get "/api/v1/hosts/:id/bring-in" do |env|
            Api.call(env) { survey_json(Hotdish::VMs::Import.survey(host_id(env))) }
          end

          post "/api/v1/hosts/:id/bring-in" do |env|
            Api.call(env) do
              fields = Params.from_request(env)
              job_id = Hotdish::VMs::Service.bring_in(host_id(env), picks(fields), actor(env), Params.restart_at(fields))
              env.response.status_code = 202
              {job_id: job_id}.to_json
            end
          end

          post "/api/v1/hosts/:id/outside/ignore" do |env|
            Api.call(env) do
              Hotdish::VMs::Import.ignore(host_id(env), Params.text(Params.from_request(env), "name") || "", actor(env))
              {ok: true}.to_json
            end
          end

          post "/api/v1/hosts/:id/outside/unignore" do |env|
            Api.call(env) do
              Hotdish::VMs::Import.unignore(host_id(env), Params.text(Params.from_request(env), "uuid") || "", actor(env))
              {ok: true}.to_json
            end
          end
        end

        def self.page(env : HTTP::Server::Context, error : String? = nil) : String
          id = env.params.url["id"].to_i64?
          name = id && Hotdish.db.reader.query_one?("SELECT name FROM hosts WHERE id = ?", id, as: String)
          return Pages.not_found(env, "hosts", "Host not found", "That host doesn't exist.", "/hosts", "Back to hosts") unless id && name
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
          render "src/views/hosts/bring_in.ecr", "src/views/layout.ecr"
        end

        def self.start(env : HTTP::Server::Context) : String
          id = host_id(env)
          fields = Params.from_form(env.params.body)
          at = nil.as(Time?)
          if Params.text(fields, "restart") == "schedule"
            at = Params.restart_at(fields) || raise Hotdish::VMs::ValidationError.new("pick a time for the restart")
          end
          job_id = Hotdish::VMs::Service.bring_in(id, picks(fields), actor(env), at)
          message = at ? "Bringing the VMs in. They restart onto Hot Dish's setup at #{timestamp(at.to_unix)}." : "Bringing the VMs in. Restart each one from its page when it suits you."
          redirect_with(env, "/jobs/#{job_id}", "success", message)
        rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
          Log.warn { "couldn't start bringing in vms: #{error.message}" }
          page(env, VMPresenter.sentence(error.message))
        end

        def self.leave_alone(env : HTTP::Server::Context, ignore : Bool) : String
          id = host_id(env)
          fields = Params.from_form(env.params.body)
          if ignore
            name = Params.text(fields, "name") || ""
            Hotdish::VMs::Import.ignore(id, name, actor(env))
            redirect_with(env, back(fields), "success", "Hot Dish will leave #{name} alone.")
          else
            Hotdish::VMs::Import.unignore(id, Params.text(fields, "uuid") || "", actor(env))
            redirect_with(env, back(fields), "success", "Hot Dish will list that VM again.")
          end
        rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
          redirect_with(env, back(Params.from_form(env.params.body)), "error", VMPresenter.sentence(error.message))
        end

        def self.picks(fields : Params::Fields) : Array(Hotdish::VMs::Service::ImportPick)
          (Params.list(fields, "vms") || [] of String).map do |name|
            Hotdish::VMs::Service::ImportPick.new(name, Params.text(fields, "user_#{name}") || "")
          end
        end

        private def self.back(fields : Params::Fields) : String
          Params.text(fields, "back") == "vms" ? "/vms" : "/system/drift"
        end

        private def self.host_id(env : HTTP::Server::Context) : Int64
          id = env.params.url["id"].to_i64?
          found = id && Hotdish.db.reader.query_one?("SELECT id FROM hosts WHERE id = ?", id, as: Int64)
          found || raise Hotdish::VMs::NotFoundError.new("that host doesn't exist")
        end

        private def self.survey_json(survey : Hotdish::VMs::Import::Survey) : String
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
