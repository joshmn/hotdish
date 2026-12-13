require "../controller"
require "json"
require "../helpers"
require "../params"
require "../presenters/vm_presenter"
require "../api"
require "../../vms/import"
require "../../vms/service/import"

module Hotdish
  module Web
    module Controllers
      class BringInController < Controller
        Log = ::Log.for("web.bring_in")

        def self.routes : Nil
          Amber::Server.router.draw :web do
            route :get, "/hosts/:id/bring-in", Hotdish::Web::Controllers::BringInController, :page
            route :head, "/hosts/:id/bring-in", Hotdish::Web::Controllers::BringInController, :page
            route :post, "/hosts/:id/bring-in", Hotdish::Web::Controllers::BringInController, :start
            route :post, "/hosts/:id/outside/ignore", Hotdish::Web::Controllers::BringInController, :ignore
            route :post, "/hosts/:id/outside/unignore", Hotdish::Web::Controllers::BringInController, :unignore
            route :get, "/api/v1/hosts/:id/bring-in", Hotdish::Web::Controllers::BringInController, :api_survey
            route :head, "/api/v1/hosts/:id/bring-in", Hotdish::Web::Controllers::BringInController, :api_survey
            route :post, "/api/v1/hosts/:id/bring-in", Hotdish::Web::Controllers::BringInController, :api_start
            route :post, "/api/v1/hosts/:id/outside/ignore", Hotdish::Web::Controllers::BringInController, :api_ignore
            route :post, "/api/v1/hosts/:id/outside/unignore", Hotdish::Web::Controllers::BringInController, :api_unignore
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
          id = request.matched_route.params["id"].to_i64?
          name = id && Hotdish.db.reader.query_one?("SELECT name FROM hosts WHERE id = ?", id, as: String)
          return Pages.not_found(context, "hosts", "Host not found", "That host doesn't exist.", "/hosts", "Back to hosts") unless id && name
          host_name = name
          host_id = id
          survey = nil.as(Hotdish::VMs::Import::Survey?)
          problem = nil.as(String?)
          begin
            survey = Hotdish::VMs::Import.survey(host_id)
          rescue unreadable : Hotdish::VMs::Error | Hotdish::Host::Error
            problem = Presenters::VMPresenter.sentence(unreadable.message)
          end
          candidate_reasons = {} of String => String
          candidate_notes = {} of String => Array(String)
          copy_reasons = [] of String
          survey.try do |found|
            found.candidates.each do |candidate|
              candidate_reasons[candidate.name] = candidate.blockers.first unless candidate.ready?
              candidate_notes[candidate.name] = candidate.notes
              copy_reasons.concat(candidate.copied_disks.compact_map(&.copy_reason))
            end
          end
          sentences = Presenters::VMPresenter.sentences(candidate_reasons.values + candidate_notes.values.flatten + copy_reasons)
          candidate_reasons.transform_values! { |reason| sentences[reason] }
          candidate_notes.transform_values! { |notes| notes.map { |note| sentences[note] } }
          title = "Bring in VMs"
          nav = "hosts"
          restart_zone = Presenters::Upcoming.zone_label
          restart_at = Presenters::VMPresenter.datetime_value(Presenters::VMPresenter.default_restart_at)
          application_layout = Presenters::ApplicationLayout.load(context)
          render "hosts/bring_in.ecr"
        end

        def start : String
          id = host_id()
          fields = Params.from_form(RequestData.form(context))
          at = nil.as(Time?)
          if Params.text(fields, "restart") == "schedule"
            at = Params.restart_at(fields) || raise Hotdish::VMs::ValidationError.new("pick a time for the restart")
          end
          job_id = Hotdish::VMs::Service.bring_in(id, picks(fields), actor(context), at)
          message = at ? "Bringing the VMs in. They restart onto Hot Dish's setup at #{timestamp(at.to_unix)}." : "Bringing the VMs in. They run fine as they are. Restart each one from its page whenever it suits you."
          redirect_with(context, "/jobs/#{job_id}", "success", message)
        rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
          Log.warn { "couldn't start bringing in vms: #{error.message}" }
          page(Presenters::VMPresenter.sentence(error.message))
        end

        def leave_alone(ignore : Bool) : String
          id = host_id()
          fields = Params.from_form(RequestData.form(context))
          if ignore
            name = Params.text(fields, "name") || ""
            Hotdish::VMs::Import.ignore(id, name, actor(context))
            redirect_with(context, back(fields), "success", "Hot Dish will leave #{name} alone.")
          else
            Hotdish::VMs::Import.unignore(id, Params.text(fields, "uuid") || "", actor(context))
            redirect_with(context, back(fields), "success", "Hot Dish will list that VM again.")
          end
        rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
          redirect_with(context, back(Params.from_form(RequestData.form(context))), "error", Presenters::VMPresenter.sentence(error.message))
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
          id = request.matched_route.params["id"].to_i64?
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
                disks:     candidate.look.disks.map { |disk| {target: disk.target, source: disk.source, bytes: disk.bytes, in_place: disk.in_place, copy_reason: disk.copy_reason} },
              }
            end,
          }.to_json
        end
      end
    end
  end
end
