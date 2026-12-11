require "./presenters/application_layout"
require "./framework"
require "./helpers"

module Hotdish
  module Web
    module Pages
      extend Helpers
      include Amber::Controller::Helpers::Render

      def self.not_found(context : HTTP::Server::Context, nav : String, heading : String, message : String, back_href : String, back_label : String) : String
        title = heading
        context.response.status_code = 404
        application_layout = Presenters::ApplicationLayout.load(context)
        render "vms/not_found.ecr"
      end
    end
  end
end
