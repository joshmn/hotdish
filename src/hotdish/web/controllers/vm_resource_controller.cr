require "../controller"
require "../pages"
require "../presenters/vm_presenter"

module Hotdish
  module Web
    module Controllers
      abstract class VMResourceController < Controller
        Log = ::Log.for("web.vms")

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
