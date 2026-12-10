require "../presenters/search_results"
require "json"
require "uri"
require "../controller"
require "../presenters/api"
require "../presenters/job_text"
require "../presenters/vm_presenter"

module Hotdish
  module Web
    module Controllers
      class SearchController < Controller
        include Presenters::SearchResults

        def self.routes : Nil
          Amber::Server.router.draw :web do
            route :get, "/api/v1/search", SearchController, :index
            route :head, "/api/v1/search", SearchController, :index
          end
        end

        def index : String?
          Api.call(context) do
            term = normalize(request.query_params["q"]? || "")
            {query: term, groups: groups(term)}.to_json
          end
        end
      end
    end
  end
end
