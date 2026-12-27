require "../params"
require "../api"
require "../presenters/vm_details"
require "../presenters/chart_controls"
require "../controller"
require "../pages"
require "../presenters/vm_presenter"

module Hotdish
  module Web
    module Controllers
      abstract class VMResourceController < Controller
        Log = ::Log.for("web.vms")

        protected def vm_page(error : String? = nil, agent_dead : Bool = false, forced_tab : String? = nil) : String
          name = request.matched_route.params["name"]
          vm = Hotdish::VMs::Repo.find_by_name?(name)
          return vm_not_found(name) unless vm
          section = request.matched_route.params["section"]?
          tab = section ? "settings" : request.matched_route.params["tab"]?
          unless forced_tab
            if target = Presenters::VMPresenter.redirect_for(vm.name, tab, section, context.request.query_params)
              Web.redirect(context, target, 301)
              return ""
            end
            unless Presenters::VMPresenter.page_exists?(tab, section)
              return Pages.not_found(context, "vms", "Page not found", "#{vm.name} doesn't have that page.", Presenters::VMPresenter.path(vm.name), "Back to #{vm.name}")
            end
          end
          page = Presenters::VMPresenter.page(vm, forced_tab || tab || "overview", request.query_params["range"]? || "", request.query_params["month"]?, request.query_params["from"]?, request.query_params["to"]?, section)
          page.error = error
          page.agent_dead = agent_dead
          title = vm.name
          nav = "vms"
          context.page.scripts = "vendor/uplot/uPlot.iife.min.js js/charts.js js/vms.js js/system.js"
          context.page.custom_metrics("vm/#{vm.id}", page.tab)
          context.page.scripts = "#{context.page.scripts} js/setup_steps.js" if vm.provisioning? && page.active_job
          context.page.styles = "vendor/uplot/uPlot.min.css"
          details = Presenters::VMDetails.new(page, request.query_params)
          chart_controls = Presenters::ChartControls.build(page.range, page.charts, page.bandwidth)
          context.page.scripts = "#{context.page.scripts} js/backups.js" if page.tab == "protect" && !vm.failed? && !(vm.provisioning? && page.active_job)
          application_layout = Presenters::ApplicationLayout.load(context)
          render "vms/show.ecr"
        end

        protected def password_page(vm : Hotdish::VMs::VM, password : String, creating : Bool, ssh_password : Bool) : String
          title = "Password for #{vm.name}"
          nav = "vms"
          current = Hotdish::VMs::Repo.find?(vm.id) || vm
          username = current.username.presence || "the VM's user"
          response.headers["Cache-Control"] = "no-store"
          context.page.scripts = "js/vms.js"
          application_layout = Presenters::ApplicationLayout.load(context)
          render "vms/password.ecr"
        end

        protected def back_path(vm : Hotdish::VMs::VM) : String
          Presenters::VMPresenter.tab_path(vm.name, RequestData.form(context)["tab"]?, RequestData.form(context)["section"]?)
        end

        protected def vm_not_found(name : String) : String
          Pages.not_found(context, "vms", "VM not found", "No VM is named #{name}.", "/vms", "Back to VMs")
        end

        protected def with_vm(& : Hotdish::VMs::VM -> String) : String
          name = request.matched_route.params["name"]
          vm = Hotdish::VMs::Repo.find_by_name?(name)
          return vm_not_found(name) unless vm
          begin
            yield vm
          rescue error : Hotdish::VMs::Error | Hotdish::Host::Error
            Log.warn { "#{vm.name}: #{error.message}" }
            redirect_with(context, back_path(vm), "error", Presenters::VMPresenter.sentence(error.message))
          end
        end
      end
    end
  end
end
