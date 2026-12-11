require "../controller"
require "../params"
require "../api"
require "../error_pages"
require "../presenters/host_presenter"
require "../presenters/vm_presenter"

module Hotdish
  module Web
    module Controllers
      abstract class HostResourceController < Controller
        alias Row = Presenters::HostInventory::Row

        def find : Row?
          id = request.matched_route.params["id"]?.try(&.to_i64?)
          id ? Presenters::HostInventory.rows.find { |row| row.id == id } : nil
        end

        def find_api : Row?
          ref = request.matched_route.params["id"]?.try(&.strip) || ""
          id = ref.to_i64?
          id ? Presenters::HostInventory.rows.find { |row| row.id == id } : Presenters::HostInventory.rows.find { |row| row.name == ref }
        end

        def back_path(row : Row, tab : String = "settings") : String
          RequestData.form(context)["back"]? == "host" ? Presenters::HostPresenter.path(row.id, tab) : "/hosts"
        end
      end
    end
  end
end
