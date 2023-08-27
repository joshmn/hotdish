require "kemal"
require "../helpers"

module Hotdish
  module Web
    module Pages
      extend Helpers

      def self.not_found(env : HTTP::Server::Context, nav : String, heading : String, message : String, back_href : String, back_label : String) : String
        title = heading
        env.response.status_code = 404
        render "src/views/vms/not_found.ecr", "src/views/layout.ecr"
      end
    end
  end
end
