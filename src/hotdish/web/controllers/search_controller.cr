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
          get "/api/v1/search" do |env|
            SearchController.new(env).index
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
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
