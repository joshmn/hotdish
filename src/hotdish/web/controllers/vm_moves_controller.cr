require "./vm_resource_controller"
require "../../vms/move"
require "../presenters/vm_move"

module Hotdish
  module Web
    module Controllers
      class VMMovesController < VMResourceController
        def self.routes : Nil
          Amber::Server.router.draw :web do
            route :get, "/vms/:name/move", Hotdish::Web::Controllers::VMMovesController, :move_page
            route :head, "/vms/:name/move", Hotdish::Web::Controllers::VMMovesController, :move_page
            route :post, "/vms/:name/move", Hotdish::Web::Controllers::VMMovesController, :move
            route :get, "/api/v1/vms/:name/move", Hotdish::Web::Controllers::VMMovesController, :api_move_destinations
            route :head, "/api/v1/vms/:name/move", Hotdish::Web::Controllers::VMMovesController, :api_move_destinations
            route :get, "/api/v1/vms/:name/move/check", Hotdish::Web::Controllers::VMMovesController, :api_check_move
            route :head, "/api/v1/vms/:name/move/check", Hotdish::Web::Controllers::VMMovesController, :api_check_move
            route :post, "/api/v1/vms/:name/move", Hotdish::Web::Controllers::VMMovesController, :api_move
          end
        end

        def api_move_destinations : String
          Api.vm(context) do |vm|
            {vm: vm.name, host_id: vm.host_id, host: Hotdish::VMs::Move.host_name(vm.host_id), destinations: Hotdish::VMs::Move.destinations(vm)}.to_json
          end
        end

        def api_check_move : String
          Api.vm(context) do |vm|
            fields = Params.from_form(request.query_params)
            host_id = Params.existing_host_id(fields)
            probe = Params.bool(Params.text(fields, "probe"), true)
            {plan: Hotdish::VMs::Move.check(vm, host_id, Params.text(fields, "address"), probe)}.to_json
          end
        end

        def api_move : String
          Api.vm(context) do |vm|
            fields = Params.from_request(context)
            host_id = Params.existing_host_id(fields)
            force_off = Params.bool(Params.text(fields, "force_off"), false)
            by_hand = Params.bool(Params.text(fields, "network_by_hand"), false)
            job_id = Hotdish::VMs::Move.start(vm, host_id, Params.text(fields, "address"), force_off, Params.confirm_name(fields), actor(context), by_hand)
            response.status_code = 202
            {job_id: job_id}.to_json
          end
        end

        def move_page : String
          name = request.matched_route.params["name"]
          vm = Hotdish::VMs::Repo.find_by_name?(name)
          return vm_not_found(name) unless vm
          title = "Move #{vm.name}"
          nav = "vms"
          source_name = Hotdish::VMs::Move.host_name(vm.host_id) || "unknown"
          destinations = Hotdish::VMs::Move.destinations(vm)
          plan = nil
          check_error = nil
          picked_address = request.query_params["address_mode"]? == "auto" ? nil : request.query_params["address"]?.presence
          selected_id = request.query_params["to"]?.try(&.to_i64?)
          if host_id = selected_id
            begin
              plan = Hotdish::VMs::Move.check(vm, host_id, picked_address)
            rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
              check_error = Presenters::VMPresenter.sentence(error.message)
            end
          end
          context.page.scripts = "js/vms.js"
          move = Presenters::VMMove.new(destinations, plan, picked_address)
          application_layout = Presenters::ApplicationLayout.load(context)
          render "vms/move.ecr"
        end

        def move : String
          with_vm do |vm|
            fields = Params.from_form(RequestData.form(context))
            host_id = Params.existing_host_id(fields)
            force_off = Params.bool(Params.text(fields, "force_off"), false)
            by_hand = Params.bool(Params.text(fields, "network_by_hand"), false)
            job_id = Hotdish::VMs::Move.start(vm, host_id, Params.text(fields, "address"), force_off, Params.confirm_name(fields), actor(context), by_hand)
            redirect_with(context, "/jobs/#{job_id}", "success", "Moving #{vm.name}. It stays off until it starts on the new host.")
          end
        end
      end
    end
  end
end
