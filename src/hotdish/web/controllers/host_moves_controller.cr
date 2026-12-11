require "./host_resource_controller"
require "../../remote/move"
require "../../remote/panel_move"
require "../presenters/host_move"

module Hotdish
  module Web
    module Controllers
      class HostMovesController < HostResourceController
        def self.routes : Nil
          Amber::Server.router.draw :web do
            route :get, "/hosts/move", HostMovesController, :move_page
            route :head, "/hosts/move", HostMovesController, :move_page
            route :post, "/hosts/move", HostMovesController, :move
            route :get, "/hosts/:id/panel-move", HostMovesController, :panel_move_page
            route :head, "/hosts/:id/panel-move", HostMovesController, :panel_move_page
            route :post, "/hosts/:id/panel-move", HostMovesController, :start_panel_move
          end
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
      end
    end
  end
end
